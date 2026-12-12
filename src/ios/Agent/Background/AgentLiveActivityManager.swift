import ActivityKit
import Foundation
import UIKit
import os.log

private let logger = AppLogger(category: "LiveActivity")

@MainActor
final class AgentLiveActivityManager {
    /// [T-bka-la-before-task] relevanceScore on every content we send. ActivityKit
    /// ranks an app's own Live Activities by it for the Dynamic Island. With the
    /// "Prefer Continued Background Processing" switch on, the system also shows
    /// the continued task's card (app icon, our title); a high score is the one
    /// lever we have for keeping THIS activity in the Island's main slot - if
    /// the system counts that card as ours. Harmless otherwise: we only ever
    /// run one activity. DEBUG override: UserDefaults bka.laRelevanceScore
    /// (debug.bka.setProfile liveActivityRelevance).
    nonisolated static let relevanceScoreKey = "bka.laRelevanceScore"
    nonisolated static var relevanceScore: Double {
        (UserDefaults.standard.object(forKey: relevanceScoreKey) as? Double) ?? 100
    }

    static let shared = AgentLiveActivityManager()
    private init() {}

    private var currentActivity: Any?
    private var startTime: Date?

    /// [T-ios-live-activity-privacy-mode] Read-only view of the current task's
    /// start time, so Privacy Mode notifications can report elapsed duration
    /// ("1 task completed · 2m 15s") without introducing separate time tracking.
    /// nil when no Live Activity run is in flight.
    var taskStartTime: Date? { startTime }
    private var carouselIndex: Int = 0
    private var updateCount: Int = 0
    /// Toggled on every Live Activity refresh to alternate the Dynamic Island
    /// minimal icon between the latest-tool icon and the session-count badge.
    private var minimalShowsTool: Bool = false
    private var lastPushedState: Any?
    private var lastPushDate: Date = .distantPast
    private var pendingState: Any?
    private var pendingPushWorkItem: DispatchWorkItem?

    private var lastRenewDate: Date = .distantPast
    private static let minRenewInterval: TimeInterval = 5.0

    /// [T-ios-liveactivity-renew-bg-race] When a renew ends the old activity but
    /// the restart fails because the app slipped to the background mid-renew
    /// ("Target is not foreground"), we stash the state here and re-`start` it on
    /// the next foreground return so the Live Activity isn't left missing.
    private var pendingStartState: Any?

    /// [T-ios-live-activity-soft-finish] True after `finishActivity()` flips the
    /// Live Activity to its completed resting state but leaves it on screen. The
    /// next foreground return ends it (`dismissFinishedActivityOnForeground`).
    /// Cleared by start/end so a fresh task never inherits a stale "finished" flag.
    private var awaitingDismissal = false

    /// [T-la-finish-single-flight] The finish in progress. A second caller
    /// (the keep-alive manager and the session's own end both finish at run
    /// end) awaits it and then runs its own pass, instead of returning at once
    /// - returning early let that caller release its background task while the
    /// first finish was still awaiting, and the app could be suspended before
    /// the completed state was ever sent.
    private var finishChain: Task<Void, Never>?

    /// [T-la-finish-single-flight] What each session's own end said about it:
    /// its reply summary and how it ended. Recorded synchronously when that
    /// caller enters `finishActivity` / `markSessionCompleted`, so a finish
    /// already in flight (started by the keep-alive manager, which knows
    /// neither) can pick it up; consumed once pushed.
    private struct FinishDetail {
        var message: String?
        var outcome: LiveSessionEndOutcome?
        /// Details are only about the run that is ending now: an entry older
        /// than `finishDetailTTL` (a finish that never ran) is ignored, so it
        /// cannot relabel a later run of the same conversation.
        var recordedAt = Date()
    }
    private var finishDetails: [String: FinishDetail] = [:]
    private static let finishDetailTTL: TimeInterval = 60

    private func freshFinishDetail(_ sid: String) -> FinishDetail? {
        guard let d = finishDetails[sid] else { return nil }
        guard Date().timeIntervalSince(d.recordedAt) <= Self.finishDetailTTL else {
            finishDetails[sid] = nil
            return nil
        }
        return d
    }

    /// [T-la-final-state] True while an activity ended with `.default`
    /// (stopped / paused runs) still lingers on the Lock Screen. A later
    /// finish with no current activity must not tear it down with `.immediate`.
    private var endedLingering = false

    /// [T-la-completion-bypass] The next `_updateActivity` skips the throttle:
    /// set by completion events, which are discrete and must not wait out a
    /// 5s deferral the app may not survive in the background.
    private var forceNextPush = false

    /// [T-la-stale] Running states carry `staleDate = now + staleWindow`, so a
    /// card frozen by a suspended app says it may be out of date instead of
    /// showing "running" for hours. An unchanged state is re-pushed after
    /// `staleRefreshAfter` so a long, quiet tool run never looks stale.
    nonisolated static let staleWindow: TimeInterval = 120
    nonisolated static let staleRefreshAfter: TimeInterval = 60

    /// [T-la-finish-hold] How long the final update keeps its own background
    /// task, and how long the keep-alive manager keeps location / the
    /// continued task running after it, so the Lock Screen renders the final
    /// state before the app stops being allowed to update it.
    nonisolated static let finishHold: TimeInterval = 4

    private static let isActivityKitAvailable: Bool = {
        #if targetEnvironment(macCatalyst)
        return false
        #else
        if ProcessInfo.processInfo.isiOSAppOnMac {
            return false
        }
        guard #available(iOS 16.2, *) else { return false }
        // [T-ipad16-activitykit-crash] ActivityKit is WEAK-linked
        // (LC_LOAD_WEAK_DYLIB) and Live Activities came to iPad only with
        // iPadOS 17. `#available(iOS 16.2, *)` passes on iPadOS 16.2, so gated
        // code ran there and the first ActivityKit call / generic-metadata
        // instantiation dereferenced a NULL weak symbol: 1.9 crashed calling
        // a null function pointer (pc=0 via Combine), 1.10 crashed in
        // swift_getTypeByMangledName resolving Activity<AgentActivityAttributes>
        // from _endActivity (user report: iPad8,11 @ iPadOS 16.2, 100% on send).
        //
        // [T-ipad16-liveactivity-restore-crash GH#82] The dlopen probe alone
        // did NOT stop the crash on that iPad (builds 51→54, identical
        // swift_getTypeByMangledName stack, now firing from the foreground
        // session-restore task → cleanupStaleActivities): a framework binary
        // can be present in the dyld shared cache — dlopen returns a handle —
        // on a system where the Activity machinery itself is absent/broken.
        // Two additional gates:
        //  1. iPad requires iPadOS 17+ (Apple's actual Live Activity support
        //     matrix; the feature never worked on iPad 16.x anyway).
        //  2. The ActivityKit.Activity class descriptor symbol must actually
        //     resolve — if it doesn't, instantiating
        //     Activity<AgentActivityAttributes> metadata is what crashes.
        if UIDevice.current.userInterfaceIdiom == .pad {
            guard #available(iOS 17.0, *) else {
                logger.info("[LiveActivity][probe] unavailable: iPad on iPadOS 16.x")
                return false
            }
        }
        guard let handle = dlopen("/System/Library/Frameworks/ActivityKit.framework/ActivityKit", RTLD_LAZY) else {
            logger.info("[LiveActivity][probe] unavailable: dlopen failed")
            return false
        }
        guard dlsym(handle, "$s11ActivityKit0A0CMn") != nil else {
            logger.info("[LiveActivity][probe] unavailable: Activity descriptor symbol missing")
            return false
        }
        return true
        #endif
    }()

    /// Shared "can this device show Live Activities at all" check — the same
    /// hardened runtime probe the manager gates every ActivityKit call on
    /// (macCatalyst/iOS-on-Mac excluded, iPad requires iPadOS 17+, framework
    /// binary loadable AND Activity descriptor symbol present). UI that offers
    /// Live Activity preferences should hide behind this so users can't toggle
    /// a switch that does nothing on their device. [T-ipad16-liveactivity-restore-crash]
    static var isLiveActivitySupported: Bool { isActivityKitAvailable }

    func cleanupStaleActivities(source: String = "?") {
        guard Self.isActivityKitAvailable else {
            logger.info("[LiveActivity][cleanup src=\(source)] skipped: ActivityKit unavailable")
            return
        }
        if #available(iOS 16.2, *) {
            _cleanupStaleActivities(source: source)
        }
    }

    /// [T-live-activity-toggle] User preference gate (Settings → Background →
    /// Live Activity, default ON). Gates the CREATE/UPDATE entry points only;
    /// end/cleanup/finish stay allowed so flipping the switch off (or a stale
    /// activity from before the switch was off) always tears down cleanly.
    private static var isUserEnabled: Bool {
        (UserDefaults.standard.object(forKey: "liveActivityEnabled") as? Bool) ?? true
    }

    func startActivity(sessions: [LiveSessionSnapshot]) {
        guard Self.isActivityKitAvailable, Self.isUserEnabled else { return }
        if #available(iOS 16.2, *) {
            _startActivity(sessions: sessions)
        }
    }

    func updateActivity(sessions: [LiveSessionSnapshot]) {
        guard Self.isActivityKitAvailable, Self.isUserEnabled else { return }
        if #available(iOS 16.2, *) {
            _updateActivity(sessions: sessions)
        }
    }

    func endActivity() {
        guard Self.isActivityKitAvailable else { return }
        if #available(iOS 16.2, *) {
            _endActivity()
        }
    }

    /// [T-ios-live-activity-multisession-dismiss] Mark a single session as
    /// completed while other sessions are still running. Updates the Live
    /// Activity in place — the completed session shows a checkmark + last
    /// message, while remaining sessions continue refreshing normally.
    /// [T-la-final-state] `outcome` marks a session that failed, was stopped or
    /// was paused, so its card does not show the green check.
    func markSessionCompleted(sessionId: String, lastMessage: String,
                              outcome: LiveSessionEndOutcome = .completed) {
        guard Self.isActivityKitAvailable, Self.isUserEnabled else { return }
        if #available(iOS 16.2, *) {
            _markSessionCompleted(sessionId: sessionId, lastMessage: lastMessage, outcome: outcome)
        }
    }

    /// [T-ios-live-activity-soft-finish] Soft-finish: when the last task ends,
    /// DON'T tear the Live Activity down. Flip it to a "completed" resting state
    /// (checkmark + each session's last message, carousel frozen) and leave it on
    /// the Lock Screen / Dynamic Island. It's dismissed later — when the user taps
    /// it and Minis comes to the foreground (see `dismissFinishedActivityOnForeground`).
    /// Falls back to a hard end if there's no prior running snapshot to complete.
    ///
    /// [T-la-finish-single-flight] Every caller gets a finish that has actually
    /// pushed by the time this returns: a call made while another finish is in
    /// flight waits for it, then runs its own pass (which refines the card with
    /// this caller's summary / outcome). `lastMessages` and `outcomes` are
    /// recorded before waiting so the finish already in flight can use them.
    ///
    /// [T-la-final-state] When every session ended stopped or paused the card
    /// shows that state and the activity ENDS with `.default` (it stays on the
    /// Lock Screen until the system clears it or the user returns), instead of
    /// a green "completed" card or an `.immediate` end that showed nothing.
    ///
    /// - Parameter awaitCallerDetails: the keep-alive manager's finish knows no
    ///   summary or outcome; it waits briefly for the session's own end to
    ///   supply them before falling back to the stored last message.
    func finishActivity(lastMessages: [String: String] = [:],
                        outcomes: [String: LiveSessionEndOutcome] = [:],
                        awaitCallerDetails: Bool = false) async {
        guard Self.isActivityKitAvailable else { return }
        // Disabled → no soft-finish card; fall through to a hard end so any
        // activity left over from before the switch was flipped is removed.
        guard Self.isUserEnabled else {
            if #available(iOS 16.2, *) { _endActivity() }
            return
        }
        guard #available(iOS 16.2, *) else { return }
        for sid in Set(lastMessages.keys).union(outcomes.keys) {
            var detail = freshFinishDetail(sid) ?? FinishDetail()
            if let m = lastMessages[sid], !m.isEmpty { detail.message = m }
            if let o = outcomes[sid] { detail.outcome = o }
            detail.recordedAt = Date()
            finishDetails[sid] = detail
        }
        let previous = finishChain
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await self?._finishActivity(awaitCallerDetails: awaitCallerDetails)
        }
        finishChain = task
        await task.value
        if finishChain == task { finishChain = nil }
    }

    /// [T-ios-delete-session-live-activity] Called when a session is deleted.
    /// Removes the session from the Live Activity so the Dynamic Island / Lock
    /// Screen never keeps showing content from a deleted conversation: if other
    /// sessions are still represented the activity updates in place without the
    /// deleted one; otherwise it ends immediately (dismissalPolicy .immediate).
    func handleSessionDeleted(_ sessionId: String) {
        guard Self.isActivityKitAvailable else { return }
        if #available(iOS 16.2, *) {
            _handleSessionDeleted(sessionId)
        }
    }

    /// Called on foreground return. If a soft-finished ("completed") activity is
    /// lingering, end it now that the user is back in the app.
    func dismissFinishedActivityOnForeground() {
        guard Self.isActivityKitAvailable else { return }
        if #available(iOS 16.2, *) {
            let completedState = (lastPushedState as? AgentActivityAttributes.ContentState)?.allCompleted == true
            guard awaitingDismissal || completedState else { return }
            logger.info("[LiveActivity][finish] foreground return — dismissing completed activity (awaitingDismissal=\(awaitingDismissal) completedState=\(completedState))")
            _endActivity()
            let remaining = SessionActivityTracker.shared.liveActivitySessions
            if !remaining.isEmpty {
                logger.info("[LiveActivity][finish] \(remaining.count) session(s) still active after dismiss — restarting activity")
                BackgroundKeepAliveManager.shared.updateLiveActivityIfNeeded(source: "postDismissRecovery")
            }
        }
    }

    // MARK: - Audio state (T-ios-live-activity-audio-toggle)

    /// Current audio state read from the app's global player. Nil-safe snapshot so
    /// every ContentState we build can carry the audio fields, and so start /
    /// keep-alive / cleanup decisions can treat "audio loaded" as a reason to keep
    /// the Live Activity alive even with zero Agent sessions.
    struct AudioState {
        var isPlaying: Bool
        /// Show the speaker button: a reply is being read, or read-aloud is on
        /// but muted (so the user can un-mute from the Live Activity, as from
        /// the in-app capsule, which also stays visible while muted).
        var isLoaded: Bool
        var title: String
        /// [T-la-mute-sync] `VoiceOutputState.isMuted`.
        var isMuted: Bool = false
    }

    static func currentAudioState() -> AudioState {
        // [T-ios-live-activity-audio-toggle] Data source is the read-aloud (TTS)
        // engine, NOT the chat audio-attachment player. `VoiceOutputState.shared`
        // mirrors both TTS engines (System AVSpeechSynthesizer + cloud
        // VoiceOutputPlayer): isReadingAloud == a reply is being read (loaded /
        // capsule visible), speechPaused == currently paused. GlobalAudioPlayer's
        // isPlaying/isLoaded never change during read-aloud, which is why the
        // toggle previously never appeared (root-cause fix for b0f3f884).
        let v = VoiceOutputState.shared
        return AudioState(isPlaying: !v.speechPaused,
                          isLoaded: v.isReadingAloud || (v.isEnabled && v.isMuted),
                          title: "",
                          isMuted: v.isMuted)
    }

    /// True when a reply is being read aloud (playing or paused) — the condition,
    /// alongside active sessions, that should keep a Live Activity on screen.
    static func isAudioActive() -> Bool {
        VoiceOutputState.shared.isReadingAloud
    }

    /// [T-ios-live-activity-audio-toggle] Drive a Live Activity update purely from
    /// an audio-state change. Starts an audio-only activity if none exists (and
    /// there are no Agent sessions), or updates the existing one in place so the
    /// play/pause icon flips promptly. Ends the activity if audio just went away
    /// and no Agent sessions remain.
    /// [T-live-activity-audio-toggle-latency] The `source` that marks a push as
    /// user-initiated (a tap on the Live Activity's audio button) and therefore
    /// exempt from the push throttle. Kept as one shared constant so the producer
    /// (VoiceOutputState.handleLiveActivityToggle) and this consumer cannot drift
    /// apart into a silently-ineffective bypass. Every OTHER source — notably the
    /// TTS engine's own `voiceOut(...)` state changes — stays throttled.
    static let userAudioToggleSource = "liveActivityToggle"

    func audioStateChanged(source: String) {
        guard Self.isActivityKitAvailable else { return }
        if #available(iOS 16.2, *) {
            _audioStateChanged(source: source)
        }
    }

    @available(iOS 16.2, *)
    private func _audioStateChanged(source: String) {
        // Only the user's own tap skips the throttle; engine-driven audio state
        // changes keep the original damping.
        let bypassRateLimit = (source == Self.userAudioToggleSource)
        let audio = Self.currentAudioState()
        let sessions = SessionActivityTracker.shared.liveActivitySessions
        logger.info("[LiveActivity][audio] src=\(source) isPlaying=\(audio.isPlaying) isLoaded=\(audio.isLoaded) muted=\(audio.isMuted) sessions=\(sessions.count) hasActivity=\(self.currentActivity != nil)")

        // Audio gone AND no sessions → let the standard end path run (unless a
        // soft-finished/awaiting-dismissal activity is deliberately lingering).
        // [T-la-mute-sync] Keyed on a reply actually being read, not on
        // `isLoaded`: muted-but-idle shows the button on an activity that is
        // already up, but must not start (or keep) an audio-only one.
        if !Self.isAudioActive() && sessions.isEmpty {
            if currentActivity != nil && !awaitingDismissal {
                logger.info("[LiveActivity][audio] audio stopped + no sessions — ending activity")
                _endActivity()
            }
            return
        }

        // Audio present (or sessions present). If nothing is on screen yet, start
        // an activity; otherwise update the existing one in place. This is the
        // audio-only start path that the session-count guards would otherwise block.
        if currentActivity == nil {
            _startActivity(sessions: BackgroundKeepAliveManager.shared.buildLiveSessionSnapshots())
        } else {
            // [T-live-activity-audio-toggle-latency] This is the audio path — it
            // is reached by the user tapping pause/resume on the Live Activity
            // (AudioTogglePlaybackIntent → Darwin notification →
            // VoiceOutputState.handleLiveActivityToggle → BackgroundKeepAliveManager
            // .audioPlaybackStateChanged → here). Bypass the push throttle so the
            // speaker glyph flips immediately instead of lagging up to 5s.
            _updateActivity(
                sessions: BackgroundKeepAliveManager.shared.buildLiveSessionSnapshots(),
                bypassRateLimit: bypassRateLimit
            )
        }
    }

    static func currentSoulName() -> String {
        let name = SoulStore.cachedMetadata.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Minis" : name
    }

    /// SF Symbol for the most-recently-invoked tool across all active sessions,
    /// for the Dynamic Island minimal icon's "latest tool" frame. Empty when no
    /// active session has a tool yet.
    static func latestToolIcon() -> String {
        guard let toolName = SessionActivityTracker.shared.latestToolName() else { return "" }
        return sfSymbol(forTool: toolName)
    }

    // MARK: - Tool icon mapping

    static func sfSymbol(forTool toolName: String) -> String {
        switch toolName {
        case "browser", "browser_use":          return "globe"
        case "shell", "shell_execute":          return "terminal"
        case "file_read":                       return "doc.text"
        case "file_write":                      return "doc.text.fill"
        case "file_edit":                       return "pencil.line"
        case "read_image":                      return "photo"
        case "memory":                          return "brain.head.profile"
        case "text":                            return "bubble.left"
        // [T-la-thinking-icon] Not lightbulb.max: its rays make it ~18pt tall at
        // .caption against ~14pt for the rest of this table, and the thin
        // outline read as a different icon set. ellipsis.bubble has
        // bubble.left's exact footprint and stroke, and "dots in a bubble"
        // still says thinking without reusing memory's brain or the soul's
        // sparkles.
        case "thinking":                        return "ellipsis.bubble"
        case "code_interpret":                  return "chevron.left.forwardslash.chevron.right"
        default:                                return "ellipsis.circle"
        }
    }

    /// Untranslated catalog key; the status line itself is built by
    /// ContinuedCardStatus.text, shared with the continued-processing card.
    static func displayName(forTool toolName: String) -> String {
        ContinuedCardStatus.toolLabel(toolName)
    }

    /// [T-la-stale] Content for a state being shown: running states expire
    /// `staleWindow` from now (the widget then reads `context.isStale` and says
    /// the card may be out of date); finished states never go stale.
    @available(iOS 16.2, *)
    private func liveContent(_ state: AgentActivityAttributes.ContentState) -> ActivityContent<AgentActivityAttributes.ContentState> {
        let stale: Date? = state.allCompleted ? nil : Date().addingTimeInterval(Self.staleWindow)
        return ActivityContent(state: state, staleDate: stale, relevanceScore: Self.relevanceScore)
    }

    // MARK: - @available implementations

    @available(iOS 16.2, *)
    private func _cleanupStaleActivities(source: String = "?") {
        // [T-ios-liveactivity-renew-bg-race] On any foreground-return cleanup,
        // first recover a Live Activity that a prior renew ended but couldn't
        // restart in the background. Runs before the renew branch below so the
        // recovered activity is the one we then (optionally) refresh.
        if source.contains("scenePhase.active") {
            resumePendingStartIfNeeded()
        }
        let enabled = ActivityAuthorizationInfo().areActivitiesEnabled
        let currentId = (currentActivity as? Activity<AgentActivityAttributes>)?.id ?? "nil"
        let stale = Activity<AgentActivityAttributes>.activities
        let staleIds = stale.map { $0.id }.joined(separator: ",")
        logger.info("[LiveActivity][cleanup src=\(source)] enabled=\(enabled) currentActivity.id=\(currentId) systemActivities.count=\(stale.count) systemIds=[\(staleIds)]")

        if currentActivity != nil {
            if awaitingDismissal {
                logger.info("[LiveActivity][cleanup src=\(source)] skip renew: awaitingDismissal — will be dismissed momentarily")
                return
            }
            let sinceLastRenew = Date().timeIntervalSince(lastRenewDate)
            // [T-ios-liveactivity-renew-kills-unregistered] Only renew an
            // activity the system has actually registered (present in
            // `Activity.activities`). ActivityKit registers + renders a freshly
            // requested activity ASYNCHRONOUSLY — for several seconds after
            // `Activity.request` returns, `systemActivities` is still empty
            // even though `currentActivity != nil`. The old condition renewed
            // purely on a 5s timer, so normal foreground/background toggling
            // while a task ran would end the just-created (not-yet-rendered)
            // activity and request a new one, which was itself killed on the
            // next foreground return — an endless churn that meant the Dynamic
            // Island NEVER appeared even though the task was active and pushes
            // "returned". Gate renew on the system having registered it first;
            // an unregistered activity has no budget to refresh anyway.
            if source.contains("scenePhase.active"),
               !stale.isEmpty,
               let prev = lastPushedState as? AgentActivityAttributes.ContentState,
               !prev.sessions.isEmpty,
               sinceLastRenew >= Self.minRenewInterval {
                // [T-ios-live-activity-task-count] Foreground-return renew must
                // reflect the CURRENT truth of who's running, not a stale copy of
                // `prev.sessions`. Filter to sessions the tracker still says are
                // active, plus explicitly-completed cards we chose to keep on
                // screen (`completedSessionSnapshots`). Anything else is stale
                // (task finished while backgrounded, VM torn down, session
                // deleted) and would otherwise inflate the count — e.g. showing
                // "8" when only 2 are really running.
                let liveIds = SessionActivityTracker.shared.liveActivitySessions
                for sid in completedSessionSnapshots.keys where !liveIds.contains(sid) {
                    completedSessionSnapshots.removeValue(forKey: sid)
                }
                let filteredSessions = prev.sessions.filter { s in
                    liveIds.contains(s.sessionId) || completedSessionSnapshots[s.sessionId] != nil
                }
                guard !filteredSessions.isEmpty else {
                    logger.info("[LiveActivity][cleanup src=\(source)] skip renew: all \(prev.sessions.count) prev session(s) stale vs tracker (liveIds=\(liveIds.count), completed=\(self.completedSessionSnapshots.count))")
                    return
                }
                let liveCount = filteredSessions.reduce(0) { $0 + ($1.isCompleted ? 0 : 1) }
                logger.info("[LiveActivity][cleanup src=\(source)] renewing on foreground return to refresh budget (last renew \(Int(sinceLastRenew))s ago, systemActivities=\(stale.count), sessions \(prev.sessions.count)→\(filteredSessions.count) live=\(liveCount))")
                let state = AgentActivityAttributes.ContentState(
                    activeSessionCount: liveCount,
                    sessions: filteredSessions,
                    carouselIndex: carouselIndex < filteredSessions.count ? carouselIndex : 0,
                    soulName: Self.currentSoulName(),
                    latestToolIcon: prev.latestToolIcon,
                    minimalShowsTool: prev.minimalShowsTool
                )
                renewActivity(with: state)
            } else {
                logger.info("[LiveActivity][cleanup src=\(source)] skip: currentActivity is not nil — assuming this process owns it")
            }
            return
        }
        guard !stale.isEmpty else {
            logger.info("[LiveActivity][cleanup src=\(source)] nothing to clean: systemActivities is empty")
            return
        }
        logger.info("[LiveActivity][cleanup src=\(source)] ending \(stale.count) stale activity(ies) from previous session")
        // [T-la-final-state] This includes a stopped / paused card left on the
        // Lock Screen by a `.default` end: the user is back, so it goes now.
        endedLingering = false
        let finalState = AgentActivityAttributes.ContentState(
            activeSessionCount: 0,
            sessions: [],
            carouselIndex: 0,
            soulName: ""
        )
        let finalContent = ActivityContent(state: finalState, staleDate: nil, relevanceScore: Self.relevanceScore)
        for activity in stale {
            let id = activity.id
            Task {
                await activity.end(finalContent, dismissalPolicy: .immediate)
                await MainActor.run {
                    logger.info("[LiveActivity][cleanup src=\(source)] ended stale id=\(id)")
                }
            }
        }
    }

    @available(iOS 16.2, *)
    private func _startActivity(sessions: [LiveSessionSnapshot]) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            logger.info("[LiveActivity][start] skipped: Activities not enabled in Settings")
            return
        }
        // [T-la-final-state] A stopped / paused card ended `.default` stays
        // until the user is back. In the background a new request fails
        // anyway ("Target is not foreground") - but only after the sweep below
        // had already removed that card with `.immediate`. (A suspended run
        // still counts as busy, so the keep-alive keeps asking for a restart.)
        if endedLingering, UIApplication.shared.applicationState == .background {
            logger.info("[LiveActivity][start] skipped: a final card is lingering and the app is in the background")
            return
        }
        // A fresh task supersedes any lingering completed activity.
        awaitingDismissal = false
        endedLingering = false

        let currentId = (currentActivity as? Activity<AgentActivityAttributes>)?.id ?? "nil"
        let stale = Activity<AgentActivityAttributes>.activities
        let staleIds = stale.map { $0.id }.joined(separator: ",")
        logger.info("[LiveActivity][start] pre: currentActivity.id=\(currentId) systemActivities.count=\(stale.count) systemIds=[\(staleIds)] sessions=\(sessions.count)")

        if !stale.isEmpty {
            logger.info("[LiveActivity][start] cleaning up \(stale.count) stale activity(ies) before start: [\(staleIds)]")
            let finalState = AgentActivityAttributes.ContentState(
                activeSessionCount: 0,
                sessions: [],
                carouselIndex: 0,
                soulName: ""
            )
            let finalContent = ActivityContent(state: finalState, staleDate: nil, relevanceScore: Self.relevanceScore)
            for old in stale {
                let id = old.id
                Task {
                    await old.end(finalContent, dismissalPolicy: .immediate)
                    await MainActor.run {
                        logger.info("[LiveActivity][start] cleanup ended id=\(id)")
                    }
                }
            }
        }

        carouselIndex = 0
        lastPushedState = nil
        lastPushDate = .distantPast
        pendingPushWorkItem?.cancel()
        pendingPushWorkItem = nil
        pendingState = nil
        lastRenewDate = Date()
        let now = Date()
        minimalShowsTool = false

        // [T-ios-live-activity-task-count] Only trust sessions the tracker still
        // considers active — the caller's `sessions` list can lag when tasks
        // finished between snapshot and start. Completed carryover snapshots
        // stay for their UI card but must NOT be counted as running.
        let liveIds = SessionActivityTracker.shared.liveActivitySessions
        let filteredInput = sessions.filter { liveIds.contains($0.sessionId) }
        let activeSids = Set(filteredInput.map { $0.sessionId })
        for s in filteredInput where s.isScheduledWait {
            completedSessionSnapshots.removeValue(forKey: s.sessionId)
        }
        var merged = filteredInput
        for (sid, snap) in completedSessionSnapshots where !activeSids.contains(sid) {
            merged.append(snap)
        }
        let liveCount = merged.reduce(0) { $0 + ($1.isCompleted ? 0 : 1) }

        for sid in completedSessionSnapshots.keys where !liveIds.contains(sid) {
            completedSessionSnapshots.removeValue(forKey: sid)
        }

        // [T-ios-live-activity-audio-toggle] Stamp audio fields on the initial
        // state so an activity started purely by audio (or with audio alongside a
        // task) renders the play/pause control from the very first frame.
        let state = withAudioState(AgentActivityAttributes.ContentState(
            activeSessionCount: liveCount,
            sessions: merged,
            carouselIndex: 0,
            soulName: Self.currentSoulName(),
            latestToolIcon: Self.latestToolIcon(),
            minimalShowsTool: minimalShowsTool
        ))
        let attributes = AgentActivityAttributes(startDate: now)
        let content = liveContent(state)

        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
            currentActivity = activity
            startTime = now
            // Record so the first _updateActivity dedup compares correctly and a
            // later audio-only end has a snapshot to reason about.
            lastPushedState = state
            lastPushDate = now
            logger.info("[LiveActivity][start] Started activity id=\(activity.id) sessions=\(sessions.count) audioLoaded=\(state.isAudioLoaded)")
        } catch {
            logger.error("[LiveActivity][start] Failed to start: \(error.localizedDescription)")
        }
    }

    /// [T-ios-live-activity-multisession-dismiss] Per-session completed state,
    /// keyed by session ID. Survives across updates so that a session marked
    /// completed stays rendered as completed even as other sessions continue
    /// to trigger updates.
    private var completedSessionSnapshots: [String: LiveSessionSnapshot] = [:]

    /// [T-ios-delete-session-live-activity] Session IDs the user has deleted.
    /// A deleted streaming session's teardown (VM cancel → endBackgroundProcessing)
    /// races with the delete cleanup and can call markSessionCompleted /
    /// finishActivity for the just-deleted session — this set makes those late
    /// calls no-ops so deleted content never reappears in the Live Activity.
    /// IDs are UUIDs, so the set stays tiny across an app run.
    private var deletedSessionIds: Set<String> = []

    @available(iOS 16.2, *)
    private func _handleSessionDeleted(_ sessionId: String) {
        deletedSessionIds.insert(sessionId)
        completedSessionSnapshots.removeValue(forKey: sessionId)

        let system = Activity<AgentActivityAttributes>.activities
        guard currentActivity != nil || !system.isEmpty else {
            logger.info("[LiveActivity][sessionDeleted] sid=\(sessionId.prefix(8)) — no activity on screen, nothing to clean")
            return
        }

        // What the activity would still represent after removing this session:
        // still-running tracker sessions plus whatever the last pushed state
        // shows (covers the soft-finished "completed" resting state, whose
        // sessions only live in lastPushedState).
        let shown = (lastPushedState as? AgentActivityAttributes.ContentState)?.sessions ?? []
        let remainingShown = shown.filter { $0.sessionId != sessionId }
        let remainingActive = SessionActivityTracker.shared.liveActivitySessions.subtracting([sessionId])

        if !remainingActive.isEmpty {
            // Other sessions still running — the normal update path rebuilds
            // snapshots from the tracker (which no longer contains the deleted
            // id) and dedups if the pushed state wouldn't change. Also covers
            // a just-started activity whose initial content isn't recorded in
            // lastPushedState yet.
            logger.info("[LiveActivity][sessionDeleted] sid=\(sessionId.prefix(8)) — \(remainingActive.count) session(s) still active, updating in place")
            BackgroundKeepAliveManager.shared.updateLiveActivityIfNeeded(source: "sessionDeleted")
            return
        }

        if remainingShown.isEmpty && completedSessionSnapshots.isEmpty {
            logger.info("[LiveActivity][sessionDeleted] sid=\(sessionId.prefix(8)) — no sessions remain, ending activity immediately")
            _endActivity()
            return
        }

        guard shown.count != remainingShown.count else {
            // Deleted session isn't displayed; other sessions' activity stays as-is.
            logger.info("[LiveActivity][sessionDeleted] sid=\(sessionId.prefix(8)) — not displayed in activity, no-op")
            return
        }

        // Soft-finished activity showing only completed sessions — push the
        // filtered state directly so the deleted one disappears while the rest
        // keep lingering until foreground dismissal.
        guard let activity = currentActivity as? Activity<AgentActivityAttributes>,
              let prev = lastPushedState as? AgentActivityAttributes.ContentState else { return }
        logger.info("[LiveActivity][sessionDeleted] sid=\(sessionId.prefix(8)) — trimming soft-finished activity to \(remainingShown.count) session(s)")
        let state = AgentActivityAttributes.ContentState(
            activeSessionCount: remainingShown.count,
            sessions: remainingShown,
            carouselIndex: 0,
            soulName: prev.soulName,
            latestToolIcon: prev.latestToolIcon,
            minimalShowsTool: false,
            allCompleted: prev.allCompleted
        )
        carouselIndex = 0
        pushState(state, activity: activity)
    }

    @available(iOS 16.2, *)
    private func _markSessionCompleted(sessionId: String, lastMessage: String,
                                       outcome: LiveSessionEndOutcome) {
        guard !deletedSessionIds.contains(sessionId) else {
            logger.info("[LiveActivity][markCompleted] sid=\(sessionId.prefix(8)) — session was deleted, skipping")
            return
        }
        let prev = (lastPushedState as? AgentActivityAttributes.ContentState)?
            .sessions.first { $0.sessionId == sessionId }
        let base = prev ?? LiveSessionSnapshot(
            sessionId: sessionId, title: AppLocalized("Agent Task"),
            toolIcon: "checkmark.circle.fill", toolStatus: "", loopIteration: 0
        )
        let snap = Self.finishedSnapshot(base, message: Self.collapseLastMessage(lastMessage), outcome: outcome)
        completedSessionSnapshots[sessionId] = snap
        // [T-la-completion-bypass] A completion is one discrete event: push it
        // now, not after a background 5s deferral the app may not live through.
        forceNextPush = true
        logger.info("[LiveActivity][markCompleted] sid=\(sessionId.prefix(8)) outcome=\(outcome.rawValue) — other sessions still active, updating in-place")
        BackgroundKeepAliveManager.shared.updateLiveActivityIfNeeded(source: "sessionCompleted")
    }

    /// [T-la-final-state] One finished card, the same for a single session's
    /// end (`markSessionCompleted`) and the whole run's (`_finishActivity`).
    private static func finishedSnapshot(_ base: LiveSessionSnapshot, message: String,
                                         outcome: LiveSessionEndOutcome) -> LiveSessionSnapshot {
        var c = base
        c.isCompleted = true
        // [T-live-activity-scheduled] A waiting card that ends up finished
        // stops counting down.
        c.scheduledWaiting = nil
        c.nextRunAt = nil
        c.runCounter = nil
        c.toolIcon = finishedIcon(outcome)
        c.toolStatus = finishedStatus(outcome)
        c.endOutcome = outcome == .completed ? nil : outcome.rawValue
        c.lastMessage = message
        return c
    }

    static func finishedIcon(_ outcome: LiveSessionEndOutcome) -> String {
        outcome.symbolName
    }

    /// Also the continued-processing card's final line (BackgroundKeepAliveManager).
    static func finishedStatus(_ outcome: LiveSessionEndOutcome) -> String {
        // [T-bka-continued-killed-card] The widget's own keys, not the shared
        // "Failed" / "Paused": those read 加载失败 (load failed) and 已停用
        // (disabled) in Chinese, which is wrong on a run's result.
        switch outcome {
        case .completed: return AppLocalized("live_activity.outcome.completed")
        case .failed: return AppLocalized("live_activity.outcome.failed")
        case .stopped: return AppLocalized("live_activity.outcome.stopped")
        case .paused: return AppLocalized("live_activity.outcome.paused")
        }
    }

    @available(iOS 16.2, *)
    /// - Parameter bypassRateLimit: skip the 3s/5s push throttle. Pass true ONLY
    ///   for discrete user-initiated events (the Live Activity audio toggle) that
    ///   demand immediate visual feedback. Agent-driven refreshes must leave this
    ///   false so the throttle keeps damping their high-frequency churn.
    ///   [T-live-activity-audio-toggle-latency]
    private func _updateActivity(sessions: [LiveSessionSnapshot], bypassRateLimit: Bool = false) {
        // [T-ios-live-activity-audio-toggle] Audio-only case: with no activity on
        // screen, restart if EITHER there are sessions OR audio is active (loaded).
        // The old guard was `!sessions.isEmpty` only, which blocked a pure-audio
        // Live Activity from ever (re)starting.
        if currentActivity == nil, !sessions.isEmpty || Self.isAudioActive() {
            logger.info("[LiveActivity][update] currentActivity is nil but sessions=\(sessions.count) audioActive=\(Self.isAudioActive()) — restarting")
            _startActivity(sessions: sessions)
            return
        }
        guard let activity = currentActivity as? Activity<AgentActivityAttributes> else {
            let systemCount = Activity<AgentActivityAttributes>.activities.count
            logger.info("[LiveActivity][update] skipped: currentActivity is nil but systemActivities.count=\(systemCount)")
            return
        }

        // [T-ios-live-activity-task-count] Trust the tracker for who's actually
        // running right now. The caller's `sessions` list is assembled upstream
        // and can carry entries whose tasks finished before this update landed;
        // if we forward them verbatim the Dynamic Island keeps showing a stale
        // running count (repro: 8 shown while only 2 isRunning).
        let liveIds = SessionActivityTracker.shared.liveActivitySessions
        let filteredInput = sessions.filter { liveIds.contains($0.sessionId) }
        let activeSids = Set(filteredInput.map { $0.sessionId })
        // [T-live-activity-scheduled] A conversation waiting for its next
        // scheduled run shows its waiting card, never an older "completed" one.
        for s in filteredInput where s.isScheduledWait {
            completedSessionSnapshots.removeValue(forKey: s.sessionId)
        }
        var mergedSessions: [LiveSessionSnapshot] = filteredInput.map { s in
            guard let snap = completedSessionSnapshots[s.sessionId] else { return s }
            return snap
        }
        for (sid, snap) in completedSessionSnapshots where !activeSids.contains(sid) {
            mergedSessions.append(snap)
        }
        let liveCount = mergedSessions.reduce(0) { $0 + ($1.isCompleted ? 0 : 1) }

        // Prune completed snapshots whose sessions are no longer tracked.
        // They get one last push above, then are removed so sessions.count
        // converges to the tracker's active count instead of growing forever.
        for sid in completedSessionSnapshots.keys where !liveIds.contains(sid) {
            completedSessionSnapshots.removeValue(forKey: sid)
        }

        if mergedSessions.count > 1 {
            carouselIndex = (carouselIndex + 1) % mergedSessions.count
        } else {
            carouselIndex = 0
        }
        let toolIcon = Self.latestToolIcon()
        minimalShowsTool = toolIcon.isEmpty ? false : !minimalShowsTool

        // [T-ios-live-activity-audio-toggle] Stamp audio fields NOW so the dedup
        // comparison below sees them — otherwise a pure audio play/pause change
        // (identical sessions) would be treated as "unchanged" and skipped, and
        // the LA icon would never flip. `pushState` stamps again harmlessly
        // (idempotent — same values).
        let state = withAudioState(AgentActivityAttributes.ContentState(
            activeSessionCount: liveCount,
            sessions: mergedSessions,
            carouselIndex: carouselIndex,
            soulName: Self.currentSoulName(),
            latestToolIcon: toolIcon,
            minimalShowsTool: minimalShowsTool
        ))

        // [T-la-stale] An unchanged state is still re-pushed once it is
        // `staleRefreshAfter` old: the push moves its staleDate on, so a long
        // quiet step (one shell command for minutes) never reads as stale while
        // the app is alive and updating.
        let sinceLastPush = Date().timeIntervalSince(lastPushDate)
        if let prev = lastPushedState as? AgentActivityAttributes.ContentState, prev == state,
           sinceLastPush < Self.staleRefreshAfter {
            logger.info("[LiveActivity][update] #\(self.updateCount) DEDUP-SKIP (state unchanged)")
            return
        }
        // [T-la-completion-bypass] A session just finished: no throttle.
        let bypassRateLimit = bypassRateLimit || forceNextPush
        forceNextPush = false

        // [T-live-activity-audio-toggle-latency] A push triggered by the user
        // TAPPING the audio button skips the throttle: the whole point of the
        // control is immediate feedback, and waiting out the interval left the
        // speaker glyph showing the wrong state for up to 5s in the background.
        // This is safe to exempt because it is a discrete, user-initiated event
        // (one tap = one push), not the high-frequency Agent tool-status churn
        // the throttle exists to damp — those callers still pass false and are
        // unaffected. The DEDUP-SKIP above still runs first, so an unchanged
        // state never reaches activity.update() even on this path.
        let isBackground = UIApplication.shared.applicationState != .active
        let minInterval: TimeInterval = isBackground ? 5.0 : 3.0
        let elapsed = Date().timeIntervalSince(lastPushDate)

        if elapsed < minInterval, !bypassRateLimit {
            pendingState = state
            if pendingPushWorkItem == nil {
                let delay = minInterval - elapsed
                logger.info("[LiveActivity][update] #\(self.updateCount) RATE-LIMIT defer \(String(format: "%.1f", delay))s (bg=\(isBackground))")
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.pendingPushWorkItem = nil
                    guard let pending = self.pendingState as? AgentActivityAttributes.ContentState else { return }
                    self.pendingState = nil
                    self.pushState(pending, activity: activity)
                }
                pendingPushWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
            return
        }

        if bypassRateLimit, elapsed < minInterval {
            logger.info("[LiveActivity][update] #\(self.updateCount) RATE-LIMIT BYPASS (audio toggle / completion, elapsed=\(String(format: "%.1f", elapsed))s < \(String(format: "%.1f", minInterval))s)")
        }
        // Cancelling any queued work item + clearing pendingState here is what
        // keeps the bypass from double-pushing: a deferred push that was already
        // scheduled would otherwise fire moments after this one and flip the
        // glyph twice. pushState() refreshes lastPushDate, so the throttle window
        // restarts from this push for every subsequent (non-bypass) caller.
        pendingPushWorkItem?.cancel()
        pendingPushWorkItem = nil
        pendingState = nil
        pushState(state, activity: activity)
    }

    /// [T-ios-live-activity-audio-toggle] Overlay the current audio state onto a
    /// ContentState right before it's pushed/requested, so every live/running
    /// state (start, update, renew, delete-trim) carries fresh audio fields
    /// without editing each construction site. The end/cleanup "empty" states
    /// intentionally do NOT go through this (they represent teardown).
    @available(iOS 16.2, *)
    private func withAudioState(_ state: AgentActivityAttributes.ContentState) -> AgentActivityAttributes.ContentState {
        let audio = Self.currentAudioState()
        var s = state
        s.isAudioPlaying = audio.isPlaying
        s.isAudioLoaded = audio.isLoaded
        s.audioTitle = audio.title
        s.isAudioMuted = audio.isMuted
        return withPrivacyRedaction(s)
    }

    /// [T-ios-live-activity-privacy-mode] Data-layer redaction: strip every
    /// conversation-derived field (session title / tool status / tool icon /
    /// last message) right before the state is pushed, so the widget degrades
    /// to "task position + status + timer" without restructuring any view.
    /// The Soul name is NOT redacted (user-chosen persona label). Chained from
    /// `withAudioState`, which is the single decorator every LIVE state passes
    /// through (both `pushState` and the initial `Activity.request`), so no
    /// construction site needs editing and no live route can bypass it.
    ///
    /// What deliberately survives redaction: `activeSessionCount`, `isCompleted`
    /// / `allCompleted` (drive the "N sessions" vs "N completed" text and the
    /// green checkmark), the audio-control fields, and `attributes.startDate`
    /// (the elapsed timer lives there, not in ContentState).
    @available(iOS 16.2, *)
    private func withPrivacyRedaction(_ state: AgentActivityAttributes.ContentState) -> AgentActivityAttributes.ContentState {
        guard BackgroundKeepAliveManager.shared.liveActivityPrivacyMode else { return state }
        var s = state
        s.privacyMode = true
        // [T-ios-live-activity-privacy-duration] soulName deliberately survives
        // redaction now: it is the user's chosen Soul persona (an identity
        // label), not conversation content — forcing "Minis" made Privacy Mode
        // gratuitously anonymous. The remaining redactions still strip
        // everything conversation-derived.
        // Neutral icon for the Dynamic Island trailing/expanded glyphs, and never
        // let the minimal icon flip to a tool glyph (it would leak which tool ran).
        s.latestToolIcon = s.allCompleted ? Self.finishedIcon(s.sharedEndOutcome ?? .completed) : Self.privacyNeutralIcon
        s.minimalShowsTool = false
        s.sessions = s.sessions.map { snap in
            var redacted = snap
            // "Agent Task" + the view's existing "1/2" index chip reads as
            // "第 1/2 个智能体任务" — task position without task content.
            redacted.title = Self.privacyTaskTitle
            // In-flight rows get a content-free "working" label; completed rows
            // show a content-free "Completed" beside the checkmark (the slot
            // where the reply summary appears outside Privacy Mode).
            redacted.toolStatus = snap.isCompleted ? "" : Self.privacyWorkingStatus
            // [T-la-final-state] A failed / stopped / paused row keeps its own
            // glyph and no text: the widget labels it from `endOutcome`, which
            // carries no conversation content.
            redacted.toolIcon = snap.isCompleted ? Self.finishedIcon(snap.endKind) : Self.privacyNeutralIcon
            redacted.lastMessage = snap.isCompleted && snap.endKind == .completed ? Self.privacyCompletedStatus : ""
            return redacted
        }
        return s
    }

    /// Neutral placeholders used by Privacy Mode. Localized so the redacted
    /// strings still match the user's language.
    private static var privacyTaskTitle: String { AppLocalized("Agent Task") }
    private static var privacyWorkingStatus: String { AppLocalized("Working…") }
    private static var privacyCompletedStatus: String { AppLocalized("Completed") }
    private static let privacyNeutralIcon = "circle.dashed"

    @available(iOS 16.2, *)
    private func pushState(_ rawState: AgentActivityAttributes.ContentState, activity: Activity<AgentActivityAttributes>) {
        let state = withAudioState(rawState)
        lastPushedState = state
        lastPushDate = Date()
        updateCount += 1
        let count = updateCount
        let content = liveContent(state)
        // [T-bka-loc-pulse] Location / lifecycle state with every push, to line
        // up a push with whether the Lock Screen actually changed.
        logger.info("[LiveActivity][push] #\(count) active=\(state.activeSessionCount) sessions=\(state.sessions.count) \(BackgroundKeepAliveManager.shared.liveActivityPushDiag)")
        let t0 = Date()
        Task {
            await activity.update(content)
            logger.info("[LiveActivity][push] #\(count) activity.update() returned in \(Int(Date().timeIntervalSince(t0) * 1000))ms activityState=\(String(describing: activity.activityState))")
        }
    }

    /// [T-bka-la-after-task] Re-create the Live Activity so it is the NEWEST
    /// system activity - testing whether the Dynamic Island's main slot goes
    /// to whichever started last. With the continued-processing task on, its
    /// card took that slot even when our activity was requested first: the
    /// task only STARTS (and shows its card) ~60ms after it is submitted, so
    /// it was the newer one either way.
    ///
    /// Requests the new activity first, synchronously, while still in the
    /// foreground, and only then ends the old one - unlike renewActivity
    /// (end, then request), which at willResignActive could lose the race to
    /// the background and leave no activity at all. Skips (logged) when not
    /// in the foreground or there is nothing to copy; on failure the old
    /// activity stays.
    func restartForIslandPriority(reason: String) {
        guard #available(iOS 16.2, *) else { return }
        restartForIslandPriorityImpl(reason: reason)
    }

    @available(iOS 16.2, *)
    private func restartForIslandPriorityImpl(reason: String) {
        let appState = UIApplication.shared.applicationState
        guard appState != .background else {
            logger.info("[LiveActivity][islandRestart] skip (\(reason)) - app in background")
            return
        }
        guard let old = currentActivity as? Activity<AgentActivityAttributes>,
              let state = lastPushedState as? AgentActivityAttributes.ContentState else {
            logger.info("[LiveActivity][islandRestart] skip (\(reason)) - no activity / state yet")
            return
        }
        let content = liveContent(state)
        do {
            let fresh = try Activity.request(
                attributes: AgentActivityAttributes(startDate: startTime ?? Date()),
                content: content,
                pushType: nil
            )
            currentActivity = fresh
            lastRenewDate = Date()
            lastPushDate = Date()
            updateCount += 1
            logger.info("[LiveActivity][islandRestart] (\(reason)) new id=\(fresh.id) appState=\(appState.rawValue) - ending old id=\(old.id)")
            Task {
                await old.end(content, dismissalPolicy: .immediate)
                logger.info("[LiveActivity][islandRestart] old id=\(old.id) ended")
            }
        } catch {
            logger.error("[LiveActivity][islandRestart] (\(reason)) request failed, keeping the old one: \(error.localizedDescription)")
        }
    }

    @available(iOS 16.2, *)
    private func renewActivity(with state: AgentActivityAttributes.ContentState, isRetry: Bool = false) {
        guard let oldActivity = currentActivity as? Activity<AgentActivityAttributes> else { return }

        guard UIApplication.shared.applicationState == .active else {
            pendingStartState = state
            if !isRetry {
                logger.info("[LiveActivity][renew] skip: app not foreground (state=\(UIApplication.shared.applicationState.rawValue)) — keeping old id=\(oldActivity.id), scheduling retry")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self else { return }
                    guard UIApplication.shared.applicationState == .active else { return }
                    guard self.currentActivity != nil else { return }
                    guard !self.awaitingDismissal else { return }
                    guard self.pendingStartState != nil else { return }
                    self.renewActivity(with: state, isRetry: true)
                }
            } else {
                logger.info("[LiveActivity][renew] retry also skipped (state=\(UIApplication.shared.applicationState.rawValue)) — pendingStartState set for foreground recovery")
            }
            return
        }

        let oldId = oldActivity.id
        let sinceLastRenew = Int(Date().timeIntervalSince(lastRenewDate))
        logger.info("[LiveActivity][renew] ending old id=\(oldId) after \(sinceLastRenew)s to reset budget")

        currentActivity = nil
        let finalContent = ActivityContent(state: state, staleDate: nil, relevanceScore: Self.relevanceScore)

        Task {
            await oldActivity.end(finalContent, dismissalPolicy: .immediate)
            logger.info("[LiveActivity][renew] old id=\(oldId) ended")

            let attributes = AgentActivityAttributes(startDate: self.startTime ?? Date())
            let content = liveContent(state)
            do {
                let newActivity = try Activity.request(
                    attributes: attributes,
                    content: content,
                    pushType: nil
                )
                self.currentActivity = newActivity
                self.lastRenewDate = Date()
                self.lastPushedState = state
                self.lastPushDate = Date()
                self.updateCount += 1
                self.pendingStartState = nil
                logger.info("[LiveActivity][renew] new id=\(newActivity.id) budget reset OK")
            } catch {
                // [T-ios-liveactivity-renew-bg-race] Plan B fallback: the foreground
                // guard above races with the async end (the app can background in the
                // ~27ms gap). If the restart still fails, stash the state and re-start
                // on the next foreground return so we recover instead of going dark.
                self.pendingStartState = state
                logger.error("[LiveActivity][renew] Failed to restart: \(error.localizedDescription) — pendingStart set for foreground recovery")
            }
        }
    }

    /// [T-ios-liveactivity-renew-bg-race] Re-start a Live Activity that a renew
    /// ended but couldn't restart (background race). Called on foreground return.
    @available(iOS 16.2, *)
    private func resumePendingStartIfNeeded() {
        guard let state = pendingStartState as? AgentActivityAttributes.ContentState else { return }
        guard UIApplication.shared.applicationState == .active else { return }
        guard Self.isActivityKitAvailable, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        // If something else already re-created an activity, just clear the flag.
        guard currentActivity == nil, !state.sessions.isEmpty else {
            pendingStartState = nil
            return
        }
        let attributes = AgentActivityAttributes(startDate: startTime ?? Date())
        let content = liveContent(state)
        do {
            let activity = try Activity.request(attributes: attributes, content: content, pushType: nil)
            currentActivity = activity
            lastRenewDate = Date()
            lastPushedState = state
            lastPushDate = Date()
            updateCount += 1
            pendingStartState = nil
            logger.info("[LiveActivity][renew] pendingStart recovered on foreground — new id=\(activity.id)")
        } catch {
            logger.error("[LiveActivity][renew] pendingStart recovery still failed: \(error.localizedDescription)")
        }
    }

    /// [T-la-finish-own-bgtask] Begin a short background task covering this
    /// finish: the stored-message lookup, the update, and `finishHold` after
    /// it. It must not depend on the caller still holding one - at run end the
    /// keep-alive is being torn down and the session's own task may already be
    /// gone. Ended once, by whichever comes first: the hold or expiry.
    private func beginFinishBackgroundTask() -> FinishBackgroundTask {
        let task = FinishBackgroundTask()
        task.id = UIApplication.shared.beginBackgroundTask(withName: "LiveActivityFinish") { [task] in
            logger.warning("[LiveActivity][finish] own background task expired")
            task.end()
        }
        logger.info("[LiveActivity][finish] own background task \(task.id == .invalid ? "REFUSED" : "begun id=\(task.id.rawValue)")")
        return task
    }

    /// Ends its background task once, from the hold or from expiry.
    private final class FinishBackgroundTask: @unchecked Sendable {
        var id: UIBackgroundTaskIdentifier = .invalid
        private var ended = false
        func end() {
            DispatchQueue.main.async { [self] in
                guard !ended else { return }
                ended = true
                if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
                id = .invalid
            }
        }
    }

    @available(iOS 16.2, *)
    private func _finishActivity(awaitCallerDetails: Bool) async {
        let finishTask = beginFinishBackgroundTask()
        // Ends after the hold, not when this returns: callers (the session end
        // posting its notification) need not wait the hold out.
        defer {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(Self.finishHold * 1_000_000_000))
                finishTask.end()
            }
        }

        guard let activity = currentActivity as? Activity<AgentActivityAttributes> else {
            // [T-la-final-state] A stopped / paused card ended with `.default`
            // stays on the Lock Screen on purpose; never wipe it here.
            if endedLingering {
                logger.info("[LiveActivity][finish] no current activity — a final card is lingering, leaving it")
            } else {
                logger.info("[LiveActivity][finish] no current activity — falling back to end")
                _endActivity()
            }
            return
        }
        guard let running = lastPushedState as? AgentActivityAttributes.ContentState,
              !running.sessions.isEmpty else {
            logger.info("[LiveActivity][finish] no running snapshot — ending instead")
            _endActivity()
            return
        }

        pendingPushWorkItem?.cancel()
        pendingPushWorkItem = nil
        pendingState = nil

        // [T-ios-delete-session-live-activity] Never soft-finish into a state
        // that displays a deleted session. If every session was deleted, hard-end.
        let runningSessions = running.sessions.filter { !deletedSessionIds.contains($0.sessionId) }
        guard !runningSessions.isEmpty else {
            logger.info("[LiveActivity][finish] all sessions deleted — ending instead of soft-finish")
            _endActivity()
            return
        }
        awaitingDismissal = true

        // [T-la-finish-single-flight] The keep-alive manager's finish starts as
        // the last session leaves the busy set - usually a moment before that
        // session's own end supplies its summary and outcome. Wait briefly for
        // them rather than painting a guess (a green "completed" for a stopped
        // run) that the next pass would have to correct.
        if awaitCallerDetails {
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline,
                  !runningSessions.allSatisfy({ $0.isCompleted || freshFinishDetail($0.sessionId) != nil }) {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }

        let soul = Self.currentSoulName()
        var completedSessions: [LiveSessionSnapshot] = []
        for s in runningSessions {
            let detail = freshFinishDetail(s.sessionId)
            // A card already finished (marked by `markSessionCompleted`, or by
            // an earlier pass) keeps its outcome and text unless this caller
            // says otherwise.
            let outcome = detail?.outcome ?? (s.isCompleted ? s.endKind : .completed)
            let message: String
            if let m = detail?.message, !m.isEmpty {
                message = Self.collapseLastMessage(m)
            } else if s.isCompleted, !s.lastMessage.isEmpty {
                message = s.lastMessage
            } else if outcome.isInterrupted {
                // The widget labels a stopped / paused row itself; the stored
                // last reply is not what happened.
                message = ""
            } else {
                message = Self.collapseLastMessage(await ChatStore.shared.getSession(s.sessionId)?.lastMessage ?? "")
            }
            completedSessions.append(Self.finishedSnapshot(s, message: message, outcome: outcome))
        }
        // [T-ios-live-activity-audio-toggle] Keep the audio control alive into the
        // completed resting state — the TTS narration of the just-finished reply
        // is often still playing, and the user should be able to pause it from the
        // lingering Live Activity.
        var finishedRaw = AgentActivityAttributes.ContentState(
            activeSessionCount: completedSessions.count,
            sessions: completedSessions,
            carouselIndex: 0,
            soulName: soul,
            latestToolIcon: "checkmark.circle.fill",
            minimalShowsTool: false,
            allCompleted: true
        )
        finishedRaw.latestToolIcon = Self.finishedIcon(finishedRaw.sharedEndOutcome ?? .completed)
        // [T-ios-live-activity-privacy-duration] Stamp the finish moment so the
        // widget can show the static total run time in the resting state. A
        // second pass keeps the first pass's moment.
        finishedRaw.finishedAt = running.allCompleted ? (running.finishedAt ?? Date()) : Date()
        let finished = withAudioState(finishedRaw)
        guard self.awaitingDismissal,
              (self.currentActivity as? Activity<AgentActivityAttributes>)?.id == activity.id else {
            logger.info("[LiveActivity][finish] dropped completed push — activity already dismissed or replaced")
            return
        }
        for s in runningSessions { finishDetails[s.sessionId] = nil }
        let content = ActivityContent(state: finished, staleDate: nil, relevanceScore: Self.relevanceScore)
        let outcomes = completedSessions.map { $0.endKind.rawValue }.joined(separator: ",")

        // [T-la-final-state] Every session stopped or paused: nothing to come
        // back to a "completed" card for. Show the final state, then END with
        // `.default` - the card stays on the Lock Screen (up to the system's
        // limit, or until the user returns), where `.immediate` made it vanish
        // with no word of what happened.
        if completedSessions.allSatisfy({ $0.endKind.isInterrupted }) {
            await activity.update(content)
            await activity.end(content, dismissalPolicy: .default)
            if (currentActivity as? Activity<AgentActivityAttributes>)?.id == activity.id {
                currentActivity = nil
                startTime = nil
                awaitingDismissal = false
                lastPushedState = nil
                completedSessionSnapshots = [:]
                endedLingering = true
            }
            logger.info("[LiveActivity][finish] activity id=\(activity.id) ended with final state [\(outcomes)] dismissal=.default")
            return
        }

        await activity.update(content)
        self.lastPushedState = finished
        self.lastPushDate = Date()
        logger.info("[LiveActivity][finish] activity id=\(activity.id) flipped to finished [\(outcomes)] (\(completedSessions.count) session(s)) — awaiting foreground dismissal")
    }

    /// Collapse a stored last-message body to a single trimmed line, capped.
    static func collapseLastMessage(_ raw: String) -> String {
        // [T-bgnotif-internal-text-leak] Never display an internal bridge turn.
        // Every Live Activity text path funnels through here, including the
        // `_finishActivity` fallback that reads `ChatStore.getSession()?.lastMessage`
        // — and that DB value is the latest assistant row with no bridge
        // exclusion, so a task interrupted by a queued message would put a
        // model-facing instruction on the lock screen. Substituting a neutral
        // status keeps the capsule truthful without exposing the prompt.
        if RawMessage.isInternalBridgeText(raw) {
            return AppLocalized("Task interrupted by a new message")
        }
        let collapsed = raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(collapsed.prefix(120))
    }

    @available(iOS 16.2, *)
    private func _endActivity() {
        awaitingDismissal = false
        endedLingering = false
        lastPushedState = nil
        pendingPushWorkItem?.cancel()
        pendingPushWorkItem = nil
        pendingState = nil
        completedSessionSnapshots = [:]
        let currentId = (currentActivity as? Activity<AgentActivityAttributes>)?.id ?? "nil"
        let finalState = AgentActivityAttributes.ContentState(
            activeSessionCount: 0,
            sessions: [],
            carouselIndex: 0,
            soulName: ""
        )
        let content = ActivityContent(state: finalState, staleDate: nil, relevanceScore: Self.relevanceScore)

        let all = Activity<AgentActivityAttributes>.activities
        let allIds = all.map { $0.id }.joined(separator: ",")
        logger.info("[LiveActivity][end] currentActivity.id=\(currentId) systemActivities.count=\(all.count) systemIds=[\(allIds)]")
        for activity in all {
            let id = activity.id
            Task {
                await activity.end(content, dismissalPolicy: .immediate)
                await MainActor.run {
                    logger.info("[LiveActivity][end] ended id=\(id)")
                }
            }
        }

        if let current = currentActivity as? Activity<AgentActivityAttributes>,
           !all.contains(where: { $0.id == current.id }) {
            let id = current.id
            logger.warning("[LiveActivity][end] currentActivity id=\(id) missing from systemActivities — ending directly")
            Task {
                await current.end(content, dismissalPolicy: .immediate)
                await MainActor.run {
                    logger.info("[LiveActivity][end] orphan currentActivity ended id=\(id)")
                }
            }
        }

        currentActivity = nil
        startTime = nil
        carouselIndex = 0
    }
}
