import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
import IOKit.pwr_mgt
#endif
import AVFoundation
import Combine

/// The keep-alive subsystem as the agent core sees it, on iOS and macOS.
///
/// iOS: every member forwards to the existing manager —
/// `BackgroundKeepAliveManager` (background time, silent audio, the
/// read-aloud settings it stores), `AgentLiveActivityManager`,
/// `AlwaysOnController`, `BackupKeepAlive` / `BackupScreenAwake`. Behavior is
/// exactly what calling the manager directly did.
///
/// macOS: an app keeps running in the background, so there is no background
/// time to buy, no silent audio, no Live Activity and no screen saver
/// (PLATFORM_DIFFS M-16, M-21). The one thing to do is keep the system from
/// idle-sleeping while an agent run or a backup is working: an
/// `IOPMAssertion` of type `PreventUserIdleSystemSleep`, held while either is
/// running and released when both stop. The display still sleeps as usual.
@MainActor
enum KeepAlive {
    // MARK: Runs

    /// Called whenever the set of sessions whose agent loop is running changes
    /// (`SessionActivityTracker.activeSessions`). iOS: nothing (background time
    /// is taken per run by `AIChatViewModel.beginBackgroundProcessing`).
    /// macOS: holds the no-idle-sleep assertion while any run is going.
    static func agentRunsChanged(running: Bool) {
        #if os(macOS)
        agentRunning = running
        SleepAssertion.set(.agentRun, running && keepMacAwake)
        #endif
    }

    #if os(macOS)
    /// Settings > Appearance > Keep Mac Awake (M-16): iOS's Keep Screen Awake
    /// key, on unless the user turned it off.
    static let keepAwakeKey = "keepScreenAwakeDuringTasks"
    static var keepMacAwake: Bool { UserDefaults.standard.object(forKey: keepAwakeKey) as? Bool ?? true }
    private static var agentRunning = false

    /// The switch moved: a run already going holds or lets go of the Mac now.
    static func keepAwakeSettingChanged() {
        SleepAssertion.set(.agentRun, agentRunning && keepMacAwake)
    }
    #endif

    /// The keep-alive intent flag (`BackgroundKeepAliveManager.isActive`).
    /// macOS: true while the no-idle-sleep assertion is held.
    static var isActive: Bool {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.isActive
        #else
        SleepAssertion.isHeld
        #endif
    }

    /// The user's Enhanced Background switch. macOS: true; a Mac app is never
    /// suspended for being in the background.
    static var enhancedBackgroundEnabled: Bool {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.enhancedBackgroundEnabled
        #else
        true
        #endif
    }

    /// Changes of the Enhanced Background switch. macOS: true, once.
    static var enhancedBackgroundEnabledPublisher: AnyPublisher<Bool, Never> {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.$enhancedBackgroundEnabled.eraseToAnyPublisher()
        #else
        Just(true).eraseToAnyPublisher()
        #endif
    }

    /// Whether the standing location session is part of keep-alive (Location
    /// Tracking is offered). macOS: false.
    nonisolated static var locationKeepAliveUsed: Bool {
        #if os(iOS)
        BackgroundKeepAliveManager.locationKeepAliveUsed
        #else
        false
        #endif
    }

    /// Whether background keep-alive is in effect, so a run never has to wait
    /// for the foreground. macOS: always true.
    static var enhancedBackgroundEffective: Bool {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.enhancedBackgroundEffective
        #else
        true
        #endif
    }

    /// iOS 26 continued-processing task. macOS: none.
    static var continuedTaskRunning: Bool {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.continuedTaskRunning
        #else
        false
        #endif
    }

    static var continuedLastBackgroundTick: Date? {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.continuedLastBackgroundTick
        #else
        nil
        #endif
    }

    static func onContinuedTaskEndedMidRun(_ body: @escaping () -> Void) {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.onContinuedTaskEndedMidRun(body)
        #endif
    }

    static func continuedSessionEnded(sessionId: String, fallbackTitle: String, message: String,
                                      outcome: LiveSessionEndOutcome) {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.continuedSessionEnded(
            sessionId: sessionId, fallbackTitle: fallbackTitle, message: message, outcome: outcome)
        #endif
    }

    /// Prepares the keep-alive manager (App Intents call it on cold start).
    static func setup() {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.setup()
        #endif
    }

    /// [T-shortcuts-eager-keepalive] Arms keep-alive before a Shortcut's run.
    /// macOS: nothing to arm.
    static func armEagerlyForShortcut(sessionId: String, caller: String) -> (armed: Bool, skipReason: String?) {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.armEagerlyForShortcut(sessionId: sessionId, caller: caller)
        #else
        (armed: false, skipReason: "macOS")
        #endif
    }

    // MARK: User attention and notifications

    /// Whether the user is not looking at Minis: the gate for "tell them when
    /// it is done" notifications. macOS: another app is in front, or Minis is
    /// hidden.
    static var userIsAway: Bool {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.userIsAway
        #else
        !NSApplication.shared.isActive || NSApplication.shared.isHidden
        #endif
    }

    /// Whether the user is away from one conversation: iOS `userIsAway`
    /// (per-chat attention is not tracked there); macOS also counts the app
    /// being in front with another chat on screen as away.
    static func userIsAway(fromSession sessionId: String?) -> Bool {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.userIsAway
        #else
        !MacNotifications.isWatching(sessionId: sessionId)
        #endif
    }

    /// Settings › Background Notifications (default on; same key on macOS).
    static var backgroundNotificationsEnabled: Bool {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.backgroundNotificationsEnabled
        #else
        UserDefaults.standard.object(forKey: "backgroundNotificationsEnabled") as? Bool ?? true
        #endif
    }

    /// [FIX-261027-33] The badge as it stands - unread conversations plus
    /// running ones - applied and returned for a notification's own `badge`
    /// (macOS: the Dock badge, src/macos/System/MacNotifications).
    @discardableResult
    static func appBadgeTotal() -> Int {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.appBadgeTotal()
        #else
        MacNotifications.refreshBadge()
        #endif
    }

    /// Posts the "task finished" notification (macOS: MacNotifications, unless
    /// the user is watching that chat).
    static func postBackgroundTaskNotification(sessionTitle: String, responseSummary: String, sessionId: String,
                                               outcome: BackgroundTurnOutcome = .completed,
                                               wasBackground: Bool? = nil, scheduledJobId: String? = nil) {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.postBackgroundTaskNotification(
            sessionTitle: sessionTitle, responseSummary: responseSummary, sessionId: sessionId,
            outcome: outcome, wasBackground: wasBackground, scheduledJobId: scheduledJobId)
        #else
        MacNotifications.postTaskFinished(sessionTitle: sessionTitle, responseSummary: responseSummary,
                                          sessionId: sessionId, outcome: outcome, scheduledJobId: scheduledJobId)
        #endif
    }

    // MARK: Silent audio

    static var silentAudioIsPlaying: Bool {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.silentAudioIsPlaying
        #else
        false
        #endif
    }

    /// The Background Speak switch (keeps reading aloud in the background).
    /// macOS: false; reading aloud simply continues there.
    static var backgroundSpeakEnabled: Bool {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.backgroundSpeakEnabled
        #else
        false
        #endif
    }

    static func stopSilentAudio() {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.stopSilentAudio()
        #endif
    }

    static func evaluateSilentAudioFromDelegate() {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.evaluateSilentAudioFromDelegate()
        #endif
    }

    /// How many media players currently hold the keep-alive audio suspended.
    static var silentAudioSuspendCount: Int {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.silentAudioSuspendCount
        #else
        0
        #endif
    }

    static func resumeSilentAudioForMedia(caller: String = #function) {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.resumeSilentAudioForMedia(caller: caller)
        #endif
    }

    static func suspendSilentAudioForMedia(caller: String = #function) {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.suspendSilentAudioForMedia(caller: caller)
        #endif
    }

    /// Restarts the keep-alive audio if it died while it should be playing.
    /// Returns whether it is playing afterwards. macOS: false.
    @discardableResult
    static func reviveSilentAudioIfDead(source: String) -> Bool {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.reviveSilentAudioIfDead(source: source)
        #else
        false
        #endif
    }

    static func audioPlaybackStateChanged(source: String) {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.audioPlaybackStateChanged(source: source)
        #endif
    }

    // MARK: Read-aloud settings (stored by the keep-alive manager on iOS)

    /// Words-per-utterance rate. macOS reads and writes the same key.
    static var speechRate: Float {
        get {
            #if os(iOS)
            BackgroundKeepAliveManager.shared.speechRate
            #else
            UserDefaults.standard.object(forKey: "speechRate") as? Float ?? AVSpeechUtteranceDefaultSpeechRate
            #endif
        }
        set {
            #if os(iOS)
            BackgroundKeepAliveManager.shared.speechRate = newValue
            #else
            UserDefaults.standard.set(newValue, forKey: "speechRate")
            #endif
        }
    }

    /// Pitch multiplier (0.5–2.0).
    static var speechPitch: Float {
        get {
            #if os(iOS)
            BackgroundKeepAliveManager.shared.speechPitch
            #else
            UserDefaults.standard.object(forKey: "speechPitch") as? Float ?? 1.0
            #endif
        }
        set {
            #if os(iOS)
            BackgroundKeepAliveManager.shared.speechPitch = newValue
            #else
            UserDefaults.standard.set(newValue, forKey: "speechPitch")
            #endif
        }
    }

    /// Read-aloud volume (0.0–1.0).
    static var speechVolume: Float {
        get {
            #if os(iOS)
            BackgroundKeepAliveManager.shared.speechVolume
            #else
            ReadAloudVolume.read(UserDefaults.standard)
            #endif
        }
        set {
            #if os(iOS)
            BackgroundKeepAliveManager.shared.speechVolume = newValue
            #else
            ReadAloudVolume.write(newValue, to: UserDefaults.standard)
            #endif
        }
    }

    /// The system voice for a language, respecting the user's voice choice.
    static func voiceForLanguage(_ lang: String) -> AVSpeechSynthesisVoice? {
        #if os(iOS)
        return BackgroundKeepAliveManager.shared.voiceForLanguage(lang)
        #else
        let identifier = UserDefaults.standard.string(forKey: lang.hasPrefix("zh") ? "speechVoiceZh" : "speechVoiceEn") ?? ""
        if !identifier.isEmpty, let voice = AVSpeechSynthesisVoice(identifier: identifier) { return voice }
        return AVSpeechSynthesisVoice(language: lang)
        #endif
    }

    // MARK: Crash diagnostics

    // The keep-alive manager's last-known state, for the crash marker.
    // macOS: nothing to report.

    static var audioSessionIsActive: Bool {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.audioSessionIsActive
        #else
        false
        #endif
    }

    static var stopDebouncePending: Bool {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.stopDebouncePending
        #else
        false
        #endif
    }

    static var lastBKAEvent: String? {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.lastBKAEvent
        #else
        nil
        #endif
    }

    static var lastBKAEventAt: Date? {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.lastBKAEventAt
        #else
        nil
        #endif
    }

    static var lastLifecycle: String? {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.lastLifecycle
        #else
        nil
        #endif
    }

    static var lastLifecycleAt: Date? {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.lastLifecycleAt
        #else
        nil
        #endif
    }

    static var lastAudioInterruption: String {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.lastAudioInterruption
        #else
        "none"
        #endif
    }

    static var lastAudioInterruptionAt: Date? {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.lastAudioInterruptionAt
        #else
        nil
        #endif
    }

    /// What holds the app in the background, for the crash heartbeat.
    static var keepAliveHeartbeat: [String: Any] {
        #if os(iOS)
        BackgroundKeepAliveManager.shared.keepAliveHeartbeat
        #else
        ["assertion": SleepAssertion.isHeld]
        #endif
    }
}

// MARK: - Live Activity

extension KeepAlive {
    /// The lock-screen Live Activity (iOS). macOS has none (M-21): every
    /// member is a no-op and `isSupported` is false.
    @MainActor
    enum LiveActivity {
        static var isSupported: Bool {
            #if os(iOS)
            AgentLiveActivityManager.isLiveActivitySupported
            #else
            false
            #endif
        }

        /// The source string that marks a push as a user tap (skips throttling).
        static var userAudioToggleSource: String {
            #if os(iOS)
            AgentLiveActivityManager.userAudioToggleSource
            #else
            "liveActivityToggle"
            #endif
        }

        static var enabled: Bool {
            get {
                #if os(iOS)
                BackgroundKeepAliveManager.shared.liveActivityEnabled
                #else
                false
                #endif
            }
            set {
                #if os(iOS)
                BackgroundKeepAliveManager.shared.liveActivityEnabled = newValue
                #endif
            }
        }

        static var privacyMode: Bool {
            get {
                #if os(iOS)
                BackgroundKeepAliveManager.shared.liveActivityPrivacyMode
                #else
                false
                #endif
            }
            set {
                #if os(iOS)
                BackgroundKeepAliveManager.shared.liveActivityPrivacyMode = newValue
                #endif
            }
        }

        static func updateIfNeeded(source: String = "?") {
            #if os(iOS)
            BackgroundKeepAliveManager.shared.updateLiveActivityIfNeeded(source: source)
            #endif
        }

        static func handleSessionDeleted(_ sessionId: String) {
            #if os(iOS)
            AgentLiveActivityManager.shared.handleSessionDeleted(sessionId)
            #endif
        }

        static func markSessionCompleted(sessionId: String, lastMessage: String,
                                         outcome: LiveSessionEndOutcome = .completed) {
            #if os(iOS)
            AgentLiveActivityManager.shared.markSessionCompleted(sessionId: sessionId, lastMessage: lastMessage,
                                                                 outcome: outcome)
            #endif
        }

        static func finishActivity(lastMessages: [String: String] = [:],
                                   outcomes: [String: LiveSessionEndOutcome] = [:]) async {
            #if os(iOS)
            await AgentLiveActivityManager.shared.finishActivity(lastMessages: lastMessages, outcomes: outcomes)
            #endif
        }
    }

    // MARK: Always-on screen

    /// The iOS always-on screen saver. macOS has none (M-16).
    @MainActor
    enum AlwaysOn {
        /// UserDefaults key of the idle delay (seconds, 0 = off).
        static let idleSecondsKey = "alwaysOnIdleSeconds"

        static func isOverriddenOff(_ sessionId: String) -> Bool {
            #if os(iOS)
            AlwaysOnController.shared.isOverriddenOff(sessionId)
            #else
            false
            #endif
        }
    }

    // MARK: Backup

    /// Keeps a backup run alive. iOS: `BackupKeepAlive` (background audio) and
    /// the opt-in `BackupScreenAwake`. macOS: the no-idle-sleep assertion.
    @MainActor
    enum Backup {
        static func begin() {
            #if os(iOS)
            BackupKeepAlive.begin()
            #else
            SleepAssertion.set(.backup, true)
            #endif
        }

        static func end() {
            #if os(iOS)
            BackupKeepAlive.end()
            #else
            SleepAssertion.set(.backup, false)
            #endif
        }

        static var screenAwakeEnabled: Bool {
            #if os(iOS)
            BackupScreenAwake.isEnabled
            #else
            false
            #endif
        }

        static func setScreenAwake(_ on: Bool) {
            #if os(iOS)
            BackupScreenAwake.set(on)
            #endif
        }
    }
}

#if os(macOS)
/// PLATFORM_DIFFS M-16: one `PreventUserIdleSystemSleep` assertion, held
/// while any reason (an agent run, a backup) wants the Mac awake.
@MainActor
private enum SleepAssertion {
    enum Reason { case agentRun, backup }

    private static var reasons: Set<Reason> = []
    private static var assertionID = IOPMAssertionID(0)
    private static let logger = AppLogger(category: "KeepAlive")

    static var isHeld: Bool { assertionID != 0 }

    static func set(_ reason: Reason, _ on: Bool) {
        if on { reasons.insert(reason) } else { reasons.remove(reason) }
        if !reasons.isEmpty, assertionID == 0 {
            var id = IOPMAssertionID(0)
            let rc = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 "Minis is running a task" as CFString, &id)
            if rc == kIOReturnSuccess { assertionID = id }
            logger.info("[KeepAlive] no-idle-sleep assertion on (\(reason)) rc=\(rc)")
        } else if reasons.isEmpty, assertionID != 0 {
            IOPMAssertionRelease(assertionID)
            assertionID = 0
            logger.info("[KeepAlive] no-idle-sleep assertion released")
        }
    }
}
#endif
