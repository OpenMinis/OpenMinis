import Foundation
import UIKit

private let logger = AppLogger(category: "QuickAction")

/// Home-screen Quick Actions (`UIApplicationShortcutItem`); iOS only.
extension QuickActionRouter {
    /// Install the dynamic shortcut items on the running app. Idempotent —
    /// can be called multiple times without growing the list. We always
    /// overwrite so removing / re-ordering only requires editing one
    /// place.
    static func registerShortcutItems() {
        let items: [UIApplicationShortcutItem] = [
            UIApplicationShortcutItem(
                type: ShortcutType.newChat,
                localizedTitle: AppLocalized("shortcut.newChat.title"),
                localizedSubtitle: nil,
                icon: UIApplicationShortcutIcon(systemImageName: "bubble.left.and.bubble.right"),
                userInfo: nil
            ),
            UIApplicationShortcutItem(
                type: ShortcutType.voiceChat,
                localizedTitle: AppLocalized("shortcut.voiceChat.title"),
                localizedSubtitle: nil,
                icon: UIApplicationShortcutIcon(systemImageName: "mic.fill"),
                userInfo: nil
            ),
            UIApplicationShortcutItem(
                type: ShortcutType.cameraChat,
                localizedTitle: AppLocalized("shortcut.cameraChat.title"),
                localizedSubtitle: nil,
                icon: UIApplicationShortcutIcon(systemImageName: "camera.fill"),
                userInfo: nil
            ),
        ]
        UIApplication.shared.shortcutItems = items
        logger.info("registerShortcutItems installed=\(items.count)")
    }

    /// Entry point called by `AppDelegate` for both cold-launch
    /// shortcut items (via launchOptions) and warm taps. Returns true
    /// when the shortcut type was recognized, so the system can mark
    /// the request as handled.
    @discardableResult
    func handle(_ shortcutItem: UIApplicationShortcutItem) -> Bool {
        logger.info("handle shortcut type=\(shortcutItem.type)")
        let action: MinisQuickAction
        switch shortcutItem.type {
        case ShortcutType.newChat: action = .newChat
        case ShortcutType.voiceChat: action = .voiceChat
        case ShortcutType.cameraChat: action = .cameraChat
        default:
            logger.warning("unknown shortcut type: \(shortcutItem.type)")
            return false
        }
        perform(action, source: "shortcutItem")
        return true
    }
}
