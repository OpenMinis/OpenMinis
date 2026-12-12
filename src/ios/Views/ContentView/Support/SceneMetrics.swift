//
//  SceneMetrics.swift
//  Minis
//
//  [UI-261024-01] The size and scale of the scene the app is showing in,
//  instead of `UIScreen.main`.
//

import UIKit

/// [UI-261024-01] The size, display scale and width class of the window scene
/// the app is on screen in.
///
/// `UIScreen.main` is the device's main display, which is not where the app
/// is on a device with two displays (iPhone Duo: the 5.4" outer and the 7.6"
/// inner screen), in Split View / Slide Over, or in a Stage Manager window.
/// Sizes that cap media and panels at "half the screen" follow the scene's
/// effective geometry instead, so they track the screen and window the user
/// is actually looking at, and change when the device is folded or opened.
///
/// Main thread: read live from the foreground scene, and remembered. Other
/// threads (attachment layout can run off main) get the value the main thread
/// last saw - refreshed on every main-thread read and by `refresh()`, which
/// the home view calls whenever its size changes, so it is never older than
/// the last layout pass.
enum SceneMetrics {
    private struct Snapshot {
        var bounds: CGRect
        var screenBounds: CGRect
        var displayScale: CGFloat
        var regularWidth: Bool
    }

    private static let lock = NSLock()
    /// Before any scene has been seen (an extension, or very early launch): a
    /// phone-sized default, never a cached device screen.
    nonisolated(unsafe) private static var last = Snapshot(
        bounds: CGRect(x: 0, y: 0, width: 390, height: 844), screenBounds: CGRect(x: 0, y: 0, width: 390, height: 844),
        displayScale: 3, regularWidth: false)

    /// The scene's bounds in points (its effective geometry).
    static var bounds: CGRect { current().bounds }

    /// The bounds of the display the scene is on, in that display's
    /// coordinates - what keyboard frames (screen coordinates) compare with.
    /// The scene's own bounds are smaller in a Stage Manager / Split View
    /// window.
    static var screenBounds: CGRect { current().screenBounds }

    /// The scene's display scale (pixels per point).
    static var displayScale: CGFloat { current().displayScale }

    /// Whether the scene is regular width (iPad full / half screen, iPhone
    /// Duo's inner screen, a wide Stage Manager window).
    static var isRegularWidth: Bool { current().regularWidth }

    /// Re-read from the scene now (main thread only).
    static func refresh() {
        guard Thread.isMainThread else { return }
        _ = current()
    }

    private static func current() -> Snapshot {
        guard Thread.isMainThread else {
            lock.lock(); defer { lock.unlock() }
            return last
        }
        return MainActor.assumeIsolated {
            guard let scene = activeWindowScene() else {
                lock.lock(); defer { lock.unlock() }
                return last
            }
            let traits = scene.traitCollection
            let sceneBounds: CGRect
            if #available(iOS 26.0, *) {
                sceneBounds = scene.effectiveGeometry.coordinateSpace.bounds
            } else {
                sceneBounds = scene.coordinateSpace.bounds
            }
            let snapshot = Snapshot(
                bounds: sceneBounds,
                screenBounds: scene.screen.bounds,
                displayScale: traits.displayScale > 0 ? traits.displayScale : last.displayScale,
                regularWidth: traits.horizontalSizeClass == .regular)
            lock.lock()
            last = snapshot
            lock.unlock()
            return snapshot
        }
    }

    /// The foreground-active window scene, else any foreground one, else any.
    @MainActor
    static func activeWindowScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
            ?? scenes.first
    }
}
