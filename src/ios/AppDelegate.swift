//
//  AppDelegate.swift
//  MinisApp
//
//  Minimal UIApplicationDelegate stub mounted via
//  `@UIApplicationDelegateAdaptor` so we can receive
//  `UIApplicationShortcutItem` events. SwiftUI's `App` lifecycle does
//  not surface Home-Screen Quick Actions on its own — only the
//  legacy UIKit delegate path delivers them reliably across cold
//  launch (via launchOptions) AND warm tap (via
//  `application(_:performActionFor:completionHandler:)`).
//
//  Everything else (URL handling, scene phase, etc.) continues to
//  flow through the SwiftUI App lifecycle — this class only forwards
//  shortcut events to `QuickActionRouter`.
//

import CoreLocation
import UIKit

private let logger = AppLogger(category: "AppDelegate")

final class AppDelegate: NSObject, UIApplicationDelegate {

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // [FIX-261105-06] Record keyboard frames from launch, so a toast raised
        // while the keyboard is already up can sit above it.
        MinisToast.startKeyboardTracking()
        if #available(iOS 17.0, *), !BackgroundKeepAliveManager.debugAutoRetractDisabled {
            CLBackgroundActivitySession().invalidate()
        }

        // [FIX-261019-19] What started this process, and whether it could read
        // protected data then (launch-diagnostics.log keeps the last 20).
        do {
            let state: String
            switch application.applicationState {
            case .active: state = "active"
            case .inactive: state = "inactive"
            case .background: state = "background"
            @unknown default: state = "unknown"
            }
            let keys = (launchOptions?.keys.map(\.rawValue) ?? []).sorted().joined(separator: ",")
            LaunchDiagnostics.note("didFinishLaunching state=\(state) classC=\(ProtectedDataGate.sentinelReadable() ? "yes" : "NO") "
                + "classA=\(application.isProtectedDataAvailable ? "yes" : "NO") gate=\(ProtectedDataGate.isAvailable ? "open" : "closed") options=[\(keys)]")
        }

        // [T-env-diagnostic-line] Name the runtime environment once per cold
        // launch, so any log a user sends carries it without being asked.
        //
        // "Designed for iPad" (an unmodified iOS binary on Apple Silicon) and
        // Mac Catalyst (UIKit bridged onto AppKit) are indistinguishable in a
        // screenshot but share almost no rendering path, and an SDK release
        // note that explains a symptom on one does not apply to the other —
        // a macOS 27 nav-bar report already cost a round trip to establish
        // which was in play. `isiOSAppOnMac` is the authoritative
        // discriminator; the compile-time flag is logged beside it because it
        // says how the binary was BUILT, which is the other half of the answer.
        do {
            let osv = ProcessInfo.processInfo.operatingSystemVersion
            #if targetEnvironment(macCatalyst)
            let built = "catalyst"
            #else
            let built = "ios"
            #endif
            let onMac = ProcessInfo.processInfo.isiOSAppOnMac
            let mode = onMac ? "iOSAppOnMac" : (built == "catalyst" ? "catalyst" : "device")
            logger.info("[Env] mode=\(mode) idiom=\(UIDevice.current.userInterfaceIdiom.rawValue) "
                + "os=\(osv.majorVersion).\(osv.minorVersion).\(osv.patchVersion) "
                + "built=\(built) model=\(UIDevice.current.model)")
        }

        // [T-notification-tap-vs-launch-session] The UNUserNotificationCenter
        // delegate must be in place BEFORE didFinishLaunching returns, or iOS
        // never delivers a cold-launch notification tap to didReceive — the
        // app then falls through to the Launch Session preference and opens
        // the wrong (new) session. The .onAppear registration in MinisApp
        // remains as an idempotent backstop.
        ShortcutNotificationDelegate.shared.register()
        // [T-net-ios-phase2] Settings > Network: start the embedded Tailscale
        // node and the local proxy entry if the user turned them on. It waits
        // for the device to be unlocked (the node key is FileProtectionComplete).
        Task { @MainActor in NetworkHub.shared.bootstrap() }
        // [T-user-ask] Register the answer categories and lifecycle observers
        // before any notification response can arrive, then resume any ask
        // left behind by a killed process (§12.4).
        Task { @MainActor in
            _ = UserAskCenter.shared
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await UserAskCenter.shared.recoverAll()
        }

        // Refresh the dynamic shortcut list every cold launch. The
        // items themselves are stable, but their localized titles
        // depend on the current `String(localized:)` resolution which
        // can change when the user switches in-app language.
        Task { @MainActor in
            QuickActionRouter.registerShortcutItems()
        }
        logger.info("didFinishLaunching (scene-based; shortcut routing happens in SceneDelegate)")
        // In a scene-based SwiftUI app, `launchOptions[.shortcutItem]`
        // is NOT populated for cold-launch shortcuts — the item is
        // delivered to `scene(_:willConnectTo:options:)` via
        // `UISceneConnectionOptions.shortcutItem` instead. Warm-tap
        // shortcuts are likewise delivered to
        // `windowScene(_:performActionFor:completionHandler:)` rather
        // than the UIApplication delegate. See SceneDelegate below.
        return true
    }

    /// Tell UIKit to instantiate our `SceneDelegate` for every window
    /// scene. SwiftUI still owns the actual UIWindow + root hosting
    /// controller; this SceneDelegate only handles shortcut routing
    /// (and could add other scene-scoped hooks later).
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = SceneDelegate.self
        return config
    }
}

/// Receives Home Screen Quick Action events in a scene-based SwiftUI
/// app. Mounted via `AppDelegate.configurationForConnecting`.
///
/// Two delivery paths:
///   - Cold launch: `scene(_:willConnectTo:options:)` carries the
///     tapped item in `connectionOptions.shortcutItem`.
///   - Warm tap:    `windowScene(_:performActionFor:completionHandler:)`
///     is invoked while the scene is already attached.
///
/// Both paths forward to `QuickActionRouter.shared.handle`, which
/// bumps `newChatTrigger` (subscribed by ContentView via @ObservedObject)
/// and also posts `.newChatRequested` as a redundancy.
final class SceneDelegate: NSObject, UIWindowSceneDelegate {

    /// Required by UIWindowSceneDelegate. SwiftUI manages the actual
    /// window contents — we just record a reference for potential
    /// later use and consume the cold-launch shortcut item.
    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        if let item = connectionOptions.shortcutItem {
            logger.info("scene willConnectTo: cold-launch shortcut type=\(item.type)")
            // Bump synchronously on the main actor. ContentView's
            // `.onAppear` belt-and-braces will route any unconsumed
            // trigger as soon as it mounts.
            Task { @MainActor in
                _ = QuickActionRouter.shared.handle(item)
            }
        } else {
            logger.info("scene willConnectTo (no shortcut)")
        }
        // [T-ios-ipad-airdrop-provider-json-no-import] Cold-launch URL
        // delivery. When the app is NOT already running and the user AirDrops
        // (or "Open in Minis") a file, the file:// URL arrives here in
        // `connectionOptions.urlContexts`. On the iPad AirDrop path it arrived
        // ONLY here, so without forwarding it the Provider-JSON import prompt
        // never appeared. On iOS 26 `.onOpenURL` receives the same URL too
        // ([T-deeplink-dedupe-lock]); IncomingURLRouter keeps one of the two.
        if !connectionOptions.urlContexts.isEmpty {
            Self.handleURLContexts(connectionOptions.urlContexts, phase: "willConnectTo")
        }
    }

    func windowScene(
        _ windowScene: UIWindowScene,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        logger.info("windowScene performActionFor type=\(shortcutItem.type)")
        Task { @MainActor in
            let handled = QuickActionRouter.shared.handle(shortcutItem)
            completionHandler(handled)
        }
    }

    // [T-ios-ipad-airdrop-provider-json-no-import] Warm URL delivery. When the
    // app is ALREADY running, AirDrop / "Open in Minis" delivers the file URL
    // here. A custom scene delegate must implement this or the URL is dropped
    // (SwiftUI's `.onOpenURL` no longer auto-receives it). Same pipeline as the
    // cold-launch path above and as MinisApp's `.onOpenURL`.
    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        Self.handleURLContexts(URLContexts, phase: "openURLContexts")
    }

    /// Hand each opened URL to `IncomingURLRouter`, the same entry MinisApp's
    /// `.onOpenURL` uses.
    ///
    /// [T-deeplink-dedupe-lock] On iOS 26 SwiftUI still delivers these URLs to
    /// `.onOpenURL` as well, so routing them here directly ran every minis://
    /// link twice (seen on vphone, iOS 26.6, cold and warm), and the cold
    /// path skipped the app-lock hold that `.onOpenURL` had. The scene path
    /// stays because some launches reached only it (5f1f6eb28: iPad AirDrop);
    /// the router drops the second copy of one open and parks URLs while the
    /// app is locked.
    private static func handleURLContexts(_ contexts: Set<UIOpenURLContext>, phase: String) {
        for context in contexts {
            let url = context.url
            logger.info("[Share] scene \(phase) URL: \(url.absoluteString)")
            Task { @MainActor in
                IncomingURLRouter.shared.receive(url, from: .scene)
            }
        }
    }

    func applicationWillTerminate(_ application: UIApplication) {
        CrashReporter.shared.onWillTerminate()
        // [T-ios-bgactivitysession-leak] Retract the background location session
        // + Live Activity on a clean exit so the system location indicator
        // doesn't stay pinned to the Dynamic Island after the app is gone.
        MainActor.assumeIsolated {
            BackgroundKeepAliveManager.shared.prepareForTermination()
        }
    }
}
