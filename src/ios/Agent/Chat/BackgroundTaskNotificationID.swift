import Foundation

// [T-sched-notif-in-place] BEGIN bg-task-notification-id
/// Identity of the "task finished in the background" notification.
///
/// iOS replaces a delivered notification in place when a new request reuses its
/// identifier. A scheduled task fires again and again in the same conversation,
/// and with a fresh identifier per completion every run added another entry - a
/// loop every 10 minutes left a column of identical banners in Notification
/// Center. A run opened by a scheduled firing now uses one identifier per
/// (conversation, scheduled task), so each run updates that task's notification;
/// any other completion keeps its own entry, as before.
enum BackgroundTaskNotificationID {
    static func make(sessionId: String, scheduledJobId: String?, now: Date) -> String {
        if let scheduledJobId, !scheduledJobId.isEmpty {
            return "bg-task-\(sessionId)-job-\(scheduledJobId)"
        }
        return "bg-task-\(sessionId)-\(now.timeIntervalSince1970)"
    }

    /// The scheduled task whose firing opened a turn, from the text parts of the
    /// user message that opened it: a firing arrives as a `kind="scheduled"`
    /// agent callback envelope, on its own or next to other parts (a queued
    /// injection adds its reminder as a separate part).
    static func scheduledJobId(inTurnTexts texts: [String]) -> String? {
        for text in texts {
            guard let callback = AgentCallback.parse(text.trimmingCharacters(in: .whitespacesAndNewlines)),
                  callback.kind == .scheduled else { continue }
            return callback.jobId
        }
        return nil
    }
}
// [T-sched-notif-in-place] END bg-task-notification-id
