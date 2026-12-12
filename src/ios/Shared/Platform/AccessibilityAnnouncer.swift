import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Spoken announcements for VoiceOver users, on iOS and macOS.
enum AccessibilityAnnouncer {
    /// Whether VoiceOver is on.
    static var isVoiceOverRunning: Bool {
        #if os(iOS)
        UIAccessibility.isVoiceOverRunning
        #else
        NSWorkspace.shared.isVoiceOverEnabled
        #endif
    }

    /// Has VoiceOver speak `text`. iOS: `UIAccessibility.post(.announcement)`.
    /// macOS: an `announcementRequested` notification on the app.
    static func announce(_ text: String) {
        #if os(iOS)
        UIAccessibility.post(notification: .announcement, argument: text)
        #else
        NSAccessibility.post(element: NSApplication.shared as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text,
                                        .priority: NSAccessibilityPriorityLevel.high.rawValue])
        #endif
    }
}
