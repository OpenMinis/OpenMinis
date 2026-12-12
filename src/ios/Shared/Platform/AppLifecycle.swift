import Foundation
import Combine
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// App-level lifecycle that shared code can use on iOS and macOS, in place of
/// `UIApplication.shared` and the `UIApplication.*Notification` names.
///
/// On macOS an app keeps running when it loses focus, so "background" means
/// the app is hidden (⌘H), not merely inactive: `didEnterBackground` /
/// `willEnterForeground` map to `NSApplication.didHide` / `willUnhide`, and
/// `isInBackground` is true only while the app is hidden.
enum AppLifecycle {
    // MARK: Notification names

    #if os(iOS)
    static let didBecomeActive = UIApplication.didBecomeActiveNotification
    static let willResignActive = UIApplication.willResignActiveNotification
    static let didEnterBackground = UIApplication.didEnterBackgroundNotification
    static let willEnterForeground = UIApplication.willEnterForegroundNotification
    static let willTerminate = UIApplication.willTerminateNotification
    static let didReceiveMemoryWarning = UIApplication.didReceiveMemoryWarningNotification
    static let protectedDataDidBecomeAvailable = UIApplication.protectedDataDidBecomeAvailableNotification
    static let protectedDataWillBecomeUnavailable = UIApplication.protectedDataWillBecomeUnavailableNotification
    #else
    static let didBecomeActive = NSApplication.didBecomeActiveNotification
    static let willResignActive = NSApplication.willResignActiveNotification
    static let didEnterBackground = NSApplication.didHideNotification
    static let willEnterForeground = NSApplication.willUnhideNotification
    static let willTerminate = NSApplication.willTerminateNotification
    /// macOS has no memory-warning notification; `startMemoryPressureMonitor()`
    /// posts this name when the system reports warning or critical pressure.
    static let didReceiveMemoryWarning = Notification.Name("MinisDidReceiveMemoryWarning")
    /// Never posted on macOS: a logged-in user's data protection is always open.
    static let protectedDataDidBecomeAvailable = Notification.Name("MinisProtectedDataDidBecomeAvailable")
    static let protectedDataWillBecomeUnavailable = Notification.Name("MinisProtectedDataWillBecomeUnavailable")
    #endif

    /// Publisher for one of the names above, delivered where NotificationCenter posts it.
    static func publisher(for name: Notification.Name) -> NotificationCenter.Publisher {
        NotificationCenter.default.publisher(for: name)
    }

    // MARK: State

    /// The app is frontmost and receiving events (`applicationState == .active`).
    static var isActive: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .active
        #else
        NSApplication.shared.isActive
        #endif
    }

    /// iOS: `applicationState == .background`. macOS: the app is hidden.
    static var isInBackground: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .background
        #else
        NSApplication.shared.isHidden
        #endif
    }

    /// iOS: `UIApplication.shared.isProtectedDataAvailable`. macOS: always true.
    static var isProtectedDataAvailable: Bool {
        #if os(iOS)
        UIApplication.shared.isProtectedDataAvailable
        #else
        true
        #endif
    }

    /// "active", "inactive" or "background" (macOS: hidden counts as background).
    static var stateName: String {
        #if os(iOS)
        switch UIApplication.shared.applicationState {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
        #else
        if NSApplication.shared.isHidden { return "background" }
        return NSApplication.shared.isActive ? "active" : "inactive"
        #endif
    }

    /// For logs: iOS `applicationState.rawValue` (0 active, 1 inactive,
    /// 2 background); macOS "active" / "inactive" / "hidden".
    static var stateDescription: String {
        #if os(iOS)
        "\(UIApplication.shared.applicationState.rawValue)"
        #else
        NSApplication.shared.isHidden ? "hidden" : (NSApplication.shared.isActive ? "active" : "inactive")
        #endif
    }

    /// iOS: `UIApplication.isIdleTimerDisabled` (keeps the screen on).
    /// macOS: holds a ProcessInfo activity that stops display sleep while true.
    static var isIdleTimerDisabled: Bool {
        get {
            #if os(iOS)
            UIApplication.shared.isIdleTimerDisabled
            #else
            displaySleepActivity != nil
            #endif
        }
        set {
            #if os(iOS)
            UIApplication.shared.isIdleTimerDisabled = newValue
            #else
            if newValue, displaySleepActivity == nil {
                displaySleepActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Minis keeps the screen on")
            } else if !newValue, let activity = displaySleepActivity {
                ProcessInfo.processInfo.endActivity(activity)
                displaySleepActivity = nil
            }
            #endif
        }
    }

    #if os(macOS)
    nonisolated(unsafe) private static var displaySleepActivity: NSObjectProtocol?
    #endif

    // MARK: Actions

    /// Opens a URL in the app that handles it (browser, Settings, another app).
    static func open(_ url: URL, completion: ((Bool) -> Void)? = nil) {
        #if os(iOS)
        UIApplication.shared.open(url, options: [:], completionHandler: completion)
        #else
        completion?(NSWorkspace.shared.open(url))
        #endif
    }

    /// [FEAT-261108-05] Whether a file can be shown in the system file manager
    /// (Finder). Mac only; iOS has no equivalent from inside an app.
    static var canRevealInFinder: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    /// Shows a file or folder selected in Finder (Mac); no-op on iOS.
    static func revealInFinder(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting([url])
        #endif
    }

    /// Whether some installed app can open the URL.
    static func canOpen(_ url: URL) -> Bool {
        #if os(iOS)
        UIApplication.shared.canOpenURL(url)
        #else
        NSWorkspace.shared.urlForApplication(toOpen: url) != nil
        #endif
    }

    // MARK: Background time

    /// iOS: `beginBackgroundTask(withName:expirationHandler:)`, unchanged.
    /// macOS: a `ProcessInfo` activity that keeps App Nap and idle sleep from
    /// suspending the work. It never expires, so `expirationHandler` never runs.
    static func beginBackgroundTask(withName name: String?, expirationHandler: (() -> Void)? = nil) -> BackgroundTaskIdentifier {
        #if os(iOS)
        UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expirationHandler)
        #else
        BackgroundTaskIdentifier.begin(name ?? "Minis background task")
        #endif
    }

    static func endBackgroundTask(_ identifier: BackgroundTaskIdentifier) {
        #if os(iOS)
        UIApplication.shared.endBackgroundTask(identifier)
        #else
        identifier.end()
        #endif
    }

    /// Seconds left before iOS suspends the app; `.greatestFiniteMagnitude` in
    /// the foreground, and always on macOS.
    static var backgroundTimeRemaining: TimeInterval {
        #if os(iOS)
        UIApplication.shared.backgroundTimeRemaining
        #else
        .greatestFiniteMagnitude
        #endif
    }

    // MARK: Memory pressure (macOS)

    #if os(macOS)
    nonisolated(unsafe) private static var memoryPressureSource: DispatchSourceMemoryPressure?

    /// Posts `didReceiveMemoryWarning` on the main queue when the system
    /// reports memory pressure. Call once at launch; later calls do nothing.
    static func startMemoryPressureMonitor() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler {
            NotificationCenter.default.post(name: didReceiveMemoryWarning, object: nil)
        }
        source.resume()
        memoryPressureSource = source
    }
    #endif
}

#if os(iOS)
typealias BackgroundTaskIdentifier = UIBackgroundTaskIdentifier
#else
/// macOS stand-in for `UIBackgroundTaskIdentifier`: same `.invalid` /
/// `rawValue` surface, backed by a `ProcessInfo` activity.
struct BackgroundTaskIdentifier: Hashable {
    let rawValue: Int
    static let invalid = BackgroundTaskIdentifier(rawValue: 0)

    nonisolated(unsafe) private static var next = 1
    nonisolated(unsafe) private static var activities: [Int: NSObjectProtocol] = [:]
    private static let lock = NSLock()

    fileprivate static func begin(_ reason: String) -> BackgroundTaskIdentifier {
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                             reason: reason)
        lock.lock(); defer { lock.unlock() }
        let id = next
        next += 1
        activities[id] = activity
        return BackgroundTaskIdentifier(rawValue: id)
    }

    fileprivate func end() {
        Self.lock.lock()
        let activity = Self.activities.removeValue(forKey: rawValue)
        Self.lock.unlock()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
    }
}
#endif
