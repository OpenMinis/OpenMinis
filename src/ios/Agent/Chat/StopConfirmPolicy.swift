import Foundation

// BEGIN StopConfirmPolicy
/// [T-stop-confirm] What a tap on the composer's stop button does. Only that
/// button asks: programmatic cancels (debug RPC, shortcuts, scheduled and sub
/// agent internals, a sub agent card's Stop, New Chat's own "Task Running"
/// alert) call `stopByUser()` / `cancel()` directly and never pass through here.
enum StopConfirmPolicy {
    /// UserDefaults key of Settings > Appearance > Confirm Before Stopping.
    static let settingsKey = "chat.confirmBeforeStopping"
    /// [T-stop-mode-longpress] OFF: the stop button stops at once unless the
    /// user opts in (Settings, the stop button's long-press, or minis-config).
    static let defaultValue = false

    enum TapAction: Equatable {
        /// [T-stop-scope] Sub agents or scheduled tasks are running besides
        /// the turn: ask whether to stop only the turn or everything.
        case chooseScope
        /// Ask "Stop this task?" first.
        case confirmStop
        /// Stop at once (the setting is off).
        case stopNow
    }

    /// Only reached while the stop button is shown, i.e. the conversation is busy.
    /// `hasBackgroundWork`: a sub agent running or queued, or a live
    /// scheduled task. Without any, both scopes are the same action, so
    /// the old behaviour stands.
    static func onTap(hasBackgroundWork: Bool, confirmEnabled: Bool) -> TapAction {
        if hasBackgroundWork { return .chooseScope }
        return confirmEnabled ? .confirmStop : .stopNow
    }

    /// [T-stop-scope] Whether a choice made in the "Stop what?" dialog still
    /// refers to what it was opened for. "Stop Current Turn Only" needs that
    /// same turn still running (a queued turn that started since is not it).
    /// "Stop Everything" applies while anything is still busy.
    static func scopeChoiceStillApplies(turnOnly: Bool, openedWhileProcessing: Bool,
                                        endCountAtOpen: Int, endCountNow: Int,
                                        isProcessing: Bool, isBusy: Bool) -> Bool {
        guard isBusy else { return false }
        guard turnOnly else { return true }
        return openedWhileProcessing && isProcessing && endCountAtOpen == endCountNow
    }

    /// Whether the dialog's Stop still refers to the task it was opened for.
    /// A dialog opened during a reply is void once that reply has ended
    /// (`endCount` moved on), even if another turn (a queued prompt) is
    /// already running. One opened while only sub agents or timers kept the
    /// conversation busy applies while it is still busy.
    static func confirmStillApplies(openedWhileProcessing: Bool, endCountAtOpen: Int,
                                    endCountNow: Int, isBusy: Bool) -> Bool {
        guard isBusy else { return false }
        return !openedWhileProcessing || endCountAtOpen == endCountNow
    }
}
// END StopConfirmPolicy

// BEGIN StopTapGuard
/// [FEAT-261027-13] The composer's stop button ignores taps for a moment
/// after a send. In a long chat the send hitches; the user, seeing no change,
/// taps again - and lands on the same button, now Stop, ending the task they
/// just sent.
///
/// A send records a deadline (`lockedUntil`), never a flag that something has
/// to clear: whether the button is locked is read from the clock at the
/// moment it matters, so view rebuilds, cancelled work or a turn that ends
/// early cannot leave it stuck. The lock covers only stop taps, never a send.
enum StopTapGuard {
    /// How long after a send a stop tap is ignored.
    static let window: TimeInterval = 1.0

    /// The deadline a send at `sentAt` sets.
    static func lockedUntil(sentAt: Date) -> Date {
        sentAt.addingTimeInterval(window)
    }

    /// Whether a stop tap at `now` is still inside the lock. Never longer
    /// than `window`: a deadline further away than that (the wall clock was
    /// set back after the send) counts as expired.
    static func isLocked(now: Date, until: Date?) -> Bool {
        guard let until else { return false }
        let remaining = until.timeIntervalSince(now)
        return remaining > 0 && remaining <= window
    }

    /// When the button must redraw for the lock's end: the deadline while it
    /// is still ahead, nothing otherwise.
    static func refreshDates(now: Date, until: Date?) -> [Date] {
        guard let until, isLocked(now: now, until: until) else { return [] }
        return [until]
    }
}
// END StopTapGuard
