import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Haptic feedback. iOS uses the UIKit feedback generators; on macOS every
/// call does nothing (trackpad haptics are left to AppKit controls).
enum Haptics {
    enum Impact { case light, medium, heavy, soft, rigid }
    enum Outcome { case success, warning, error }

    static func impact(_ style: Impact = .light) {
        #if os(iOS)
        let s: UIImpactFeedbackGenerator.FeedbackStyle
        switch style {
        case .light: s = .light
        case .medium: s = .medium
        case .heavy: s = .heavy
        case .soft: s = .soft
        case .rigid: s = .rigid
        }
        UIImpactFeedbackGenerator(style: s).impactOccurred()
        #endif
    }

    static func selection() {
        #if os(iOS)
        UISelectionFeedbackGenerator().selectionChanged()
        #endif
    }

    static func notify(_ outcome: Outcome) {
        #if os(iOS)
        let t: UINotificationFeedbackGenerator.FeedbackType
        switch outcome {
        case .success: t = .success
        case .warning: t = .warning
        case .error: t = .error
        }
        UINotificationFeedbackGenerator().notificationOccurred(t)
        #endif
    }
}
