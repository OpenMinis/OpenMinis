import Foundation

struct LiveSessionSnapshot: Codable, Hashable {
    var sessionId: String
    var title: String
    /// SF Symbol name for the current tool (e.g. "globe", "terminal", "doc.text").
    var toolIcon: String
    /// Human-readable tool status (e.g. "navigate...", "running...", "get_text...").
    var toolStatus: String
    var loopIteration: Int
    /// True once this session's task has finished. Drives the "completed" look
    /// (checkmark + last message) in the Live Activity. Defaulted so all
    /// existing snapshot construction sites compile unchanged.
    var isCompleted: Bool = false
    /// One-line summary of the final assistant reply, shown when `isCompleted`.
    var lastMessage: String = ""
    /// [T-live-activity-scheduled] True on the card of a conversation that is
    /// not running now but waits for its next scheduled run. The three fields
    /// are optional so states encoded before they existed still decode.
    var scheduledWaiting: Bool? = nil
    /// The next scheduled run; the card counts down to it. nil for a task that
    /// waits on another task's completion (no time to count down to).
    var nextRunAt: Date? = nil
    /// The chat pill's run counter ("2/30", "#7"); nil for a one-shot task.
    var runCounter: String? = nil

    /// [T-la-final-state] How a finished card ended: nil = completed normally,
    /// otherwise a `LiveSessionEndOutcome` raw value ("failed", "stopped",
    /// "paused"). A String, not the enum, so a value a later build adds still
    /// decodes here (it reads as `.completed`). Only meaningful with
    /// `isCompleted`.
    var endOutcome: String? = nil

    var isScheduledWait: Bool { scheduledWaiting == true && !isCompleted }

    var endKind: LiveSessionEndOutcome {
        endOutcome.flatMap(LiveSessionEndOutcome.init(rawValue:)) ?? .completed
    }
}

// BEGIN LiveSessionEndOutcome
/// [T-la-final-state] The final state a finished session shows in the Live
/// Activity. `.completed` is the green check; the others say the run did NOT
/// finish normally, so the card must not look like a success.
enum LiveSessionEndOutcome: String, Codable, Hashable {
    case completed
    /// The turn ended with an error.
    case failed
    /// The user stopped it.
    case stopped
    /// It did not finish but can be continued (background time ran out, or the
    /// run is resumable).
    case paused

    /// Interrupted runs end the activity instead of leaving a resting card.
    var isInterrupted: Bool { self == .stopped || self == .paused }

    /// The row's glyph, shared by the app (which stamps it as the snapshot's
    /// `toolIcon`) and the widget.
    var symbolName: String {
        switch self {
        case .completed: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .stopped: return "stop.circle.fill"
        case .paused: return "pause.circle.fill"
        }
    }
}
// END LiveSessionEndOutcome
