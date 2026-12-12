import Foundation
import Combine

// MARK: - Background Interruption Tracker

@MainActor
final class BackgroundInterruptionTracker: ObservableObject {
    static let shared = BackgroundInterruptionTracker()

    @Published var showBanner = false

    /// [T-bka-continued-hint] Why the banner is up. `.interrupted`: the system
    /// suspended a run that had no keep-alive. `.ranSlowly`: the run stayed
    /// alive in the background, but on iOS 26's continued-processing task -
    /// the fallback keep-alive, which gets about a fifth of the CPU the
    /// background-audio keep-alive does - so the banner suggests that one.
    enum Reason { case interrupted, ranSlowly }
    @Published private(set) var reason: Reason = .interrupted

    /// Deep-link focus for "Enable": the switches that make the audio
    /// keep-alive effective, plus Location Tracking - the standing location
    /// session is what keeps the Live Activity refreshing - unless location
    /// is switched off by the DEBUG override (LocationLAMode).
    static var enableFocusQuery: String {
        var q = "enhancedBackgroundExecution:true,backgroundSpeakEnabled:true"
        if KeepAlive.locationKeepAliveUsed { q += ",locationTrackingEnabled:true" }
        return q
    }

    /// How many interruptions must accumulate before the banner is shown again.
    /// Starts at 1 (remind on every interruption). Each "Remind me later" tap
    /// doubles it, clamped to [minInterval, maxInterval] — true exponential
    /// back-off: 1 → 2 → 4 → 8 → 10 (capped).
    private static let minInterval = 1
    private static let maxInterval = 10
    private static let intervalKey = "enhancedBackgroundRemindInterval"
    private static let countKey = "enhancedBackgroundInterruptionCount"

    /// Current reminder frequency (show the banner once every `remindInterval`
    /// interruptions). Defaults to 1 when unset.
    var remindInterval: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: Self.intervalKey)
            return stored <= 0 ? 1 : stored
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.intervalKey) }
    }

    /// Accumulated interruptions since the last time the banner was shown or
    /// the user tapped "Remind me later".
    private var interruptionCount: Int {
        get { UserDefaults.standard.integer(forKey: Self.countKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.countKey) }
    }

    private var wasInterrupted = false
    private var ranOnContinuedTask = false
    private var cancellables: Set<AnyCancellable> = []

    // [T-ios-scene-create-watchdog-corelocation] This singleton is first touched
    // from a SwiftUI view body (BackgroundInterruptionBanner, mounted at the app
    // root), so its init runs on the main thread during scene-create. Reaching
    // for `BackgroundKeepAliveManager.shared` HERE is what dragged that manager's
    // own dispatch_once — and, before the fix, its CoreLocation IPC — onto that
    // critical path. Keep this init free of cross-singleton work and subscribe
    // lazily instead.
    private init() {}

    /// Auto-dismiss the banner once enhanced background is turned on, so the
    /// user isn't left wondering what else they need to enable after tapping
    /// "Enable" and flipping the switch. Deferred out of `init()` (see above);
    /// idempotent, and only forces the keep-alive manager once the banner is
    /// actually being observed.
    private var didSubscribe = false
    func startObservingIfNeeded() {
        guard !didSubscribe else { return }
        didSubscribe = true
        KeepAlive.enhancedBackgroundEnabledPublisher
            .removeDuplicates()
            .sink { [weak self] enabled in
                guard let self, enabled, self.showBanner else { return }
                self.showBanner = false
            }
            .store(in: &cancellables)
    }

    func recordInterruption() {
        wasInterrupted = true
    }

    /// [T-bka-continued-hint] The continued-processing task held the app in
    /// the background (called from its progress ticks). Counted like an
    /// interruption on the next foreground return, same reminder back-off.
    func recordContinuedFallback() {
        ranOnContinuedTask = true
    }

    /// Called when app returns to foreground. Counts the interruption (or the
    /// slow continued-task period) and only surfaces the banner once the
    /// running count reaches `remindInterval`. A real interruption wins over
    /// a slow period: it is the worse outcome.
    func checkOnForeground() {
        let interrupted = wasInterrupted
        let slow = ranOnContinuedTask
        wasInterrupted = false
        ranOnContinuedTask = false
        guard interrupted || slow,
              !KeepAlive.enhancedBackgroundEffective else { return }

        interruptionCount += 1
        guard interruptionCount >= remindInterval else { return }
        // Threshold reached — reset the counter and show the banner.
        interruptionCount = 0
        reason = interrupted ? .interrupted : .ranSlowly
        showBanner = true
    }

    func dismiss() {
        showBanner = false
    }

    /// "Remind me later" — back off the reminder frequency (double it, clamped
    /// to [minInterval, maxInterval]), clear the accumulated count, and dismiss.
    func remindLaterAndDismiss() {
        let doubled = remindInterval * 2
        remindInterval = min(max(doubled, Self.minInterval), Self.maxInterval)
        interruptionCount = 0
        showBanner = false
    }
}
