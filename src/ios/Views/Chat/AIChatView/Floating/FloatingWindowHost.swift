//
//  FloatingWindowHost.swift
//  MinisApp
//
//  [FEAT-261108-03] The UIWindow the floating windows are drawn in.
//
//  A layer in the app's root view would sit under presented sheets and
//  full-screen covers, so - like the Always On overlay (AlwaysOnOverlay.swift)
//  - the windows get a UIWindow of their own:
//    - level `.normal + 10`: above the app window and everything it presents,
//      below the status bar, system alerts and Always On (`.alert + 1`);
//    - never key: the keyboard and the first responder underneath stay where
//      they are (the host never calls makeKey);
//    - touches outside the windows' frames fall through to the app (hitTest
//      returns nil there);
//    - status bar, home indicator and rotation are decided by the app window's
//      topmost controller, not by this one.
//  The keyboard is above every app window and cannot be covered, so the host
//  measures it and the windows move up out of its way.
//
//  Not excluded from UserActivityMonitor (AlwaysOnExcludedWindow): touching a
//  floating window is the user being active, so Always On must not count it
//  as idle time.
//

import Combine
import SwiftUI
import UIKit

private let logger = AppLogger(category: "FloatingWindow")

/// Passes through every touch outside the floating windows.
final class FloatingHostWindow: UIWindow {
    /// Frames (window coordinates) that take touches.
    var interactiveFrames: [CGRect] = []

    /// Whether a touch at `point` is this window's. UIKit picks the window
    /// for a touch with `point(inside:with:)` before it hit-tests inside it,
    /// so both answer the same.
    private func takesTouch(at point: CGPoint) -> Bool {
        // Something presented from a floating window (a JS alert of a page,
        // a share sheet) owns the whole window while it is up.
        if rootViewController?.presentedViewController != nil { return true }
        // A menu opened from a title bar draws in a container view added to
        // this window, outside the window frames: it gets every touch too.
        if subviews.contains(where: { String(describing: type(of: $0)).contains("ContextMenu") }) { return true }
        return interactiveFrames.contains(where: { $0.contains(point) })
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        takesTouch(at: point) && super.point(inside: point, with: event)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard takesTouch(at: point) else { return nil }
        return super.hitTest(point, with: event)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        reportGeometry()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        reportGeometry()
    }

    private func reportGeometry() {
        let insets = safeAreaInsets
        let size = bounds.size
        MainActor.assumeIsolated {
            FloatingWindowStore.shared.setHostGeometry(
                bounds: size,
                safeArea: FloatingInsets(top: insets.top, left: insets.left, bottom: insets.bottom, right: insets.right))
        }
    }
}

/// Forwards status bar, home indicator and orientation questions to the app
/// window's topmost controller, so a floating window never changes them.
final class FloatingHostController: UIHostingController<FloatingLayerView> {
    private var appTopController: UIViewController? {
        guard let scene = view.window?.windowScene else { return nil }
        let main = scene.windows.first { !($0 is FloatingHostWindow) && $0.windowLevel == .normal && !$0.isHidden }
        guard var top = main?.rootViewController else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }

    override var childForStatusBarStyle: UIViewController? { appTopController }
    override var childForStatusBarHidden: UIViewController? { appTopController }
    override var childForHomeIndicatorAutoHidden: UIViewController? { appTopController }
    override var childForScreenEdgesDeferringSystemGestures: UIViewController? { appTopController }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        appTopController?.supportedInterfaceOrientations ?? .all
    }
    override var shouldAutorotate: Bool { true }
}

@MainActor
final class FloatingWindowHost {
    static let shared = FloatingWindowHost()

    private var window: FloatingHostWindow?
    private var cancellables: Set<AnyCancellable> = []
    private var observers: [NSObjectProtocol] = []
    private var started = false

    private init() {}

    /// Subscribes once; the window itself is created when a window first shows.
    func ensureStarted() {
        guard !started else { return }
        started = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification,
                                            object: nil, queue: .main) { note in
            let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            MainActor.assumeIsolated { FloatingWindowHost.shared.keyboardChanged(endFrame: end) }
        })
        observers.append(center.addObserver(forName: UIResponder.keyboardWillHideNotification,
                                            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { FloatingWindowHost.shared.keyboardChanged(endFrame: nil) }
        })
        // Keep the pass-through frames in step with every layout change.
        let store = FloatingWindowStore.shared
        store.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { _ in FloatingWindowHost.shared.syncInteractiveFrames() }
            .store(in: &cancellables)
    }

    /// Shows the window while there is something to draw, hides it otherwise.
    func visibleWindowsDidChange(count: Int) {
        if count > 0 {
            showWindow()
        } else if let window, !window.isHidden {
            window.isHidden = true
            logger.info("[FloatingHost] hidden (no visible windows)")
        }
        syncInteractiveFrames()
    }

    func syncInteractiveFrames() {
        window?.interactiveFrames = FloatingWindowStore.shared.interactiveFrames
    }

    private func showWindow() {
        if let window {
            if window.isHidden {
                window.isHidden = false   // visible, never key
                logger.info("[FloatingHost] shown")
            }
            return
        }
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive })
        else {
            logger.warning("[FloatingHost] no foreground scene; windows stay registered")
            return
        }
        let w = FloatingHostWindow(windowScene: scene)
        w.windowLevel = .normal + 10
        w.backgroundColor = .clear
        let host = FloatingHostController(rootView: FloatingLayerView())
        host.view.backgroundColor = .clear
        w.rootViewController = host
        w.isHidden = false          // never makeKey
        window = w
        syncInteractiveFrames()
        logger.info("[FloatingHost] window created level=normal+10")
    }

    /// [G10] Presents a content's own preview from the app window's topmost
    /// controller, as a chat presents it (sheet / full screen), so it is the
    /// ordinary component - keyboard, sheets and gestures as usual - not
    /// something drawn in this window. `onDismissed` runs once it is gone.
    /// Returns the presented controller; nil when there is no app window to
    /// present from.
    func presentOriginal(_ preview: FloatingOriginalPreview, onWillDismiss: @escaping (UIView) -> Void,
                         onDismissed: @escaping () -> Void) -> UIViewController? {
        guard let top = appTopController() else {
            logger.warning("[FloatingHost] no app window to present the original preview from")
            return nil
        }
        // [G12] QuickLook is a controller of its own.
        if let controller = preview.controller {
            controller.onWillDismiss = onWillDismiss
            controller.onDismissed = onDismissed
            controller.modalPresentationStyle = .overFullScreen
            top.present(controller, animated: true)
            return controller
        }
        guard let view = preview.view else { return nil }
        let host = FloatingOriginalHostingController(rootView: view, onWillDismiss: onWillDismiss,
                                                     onDismissed: onDismissed)
        host.restoreScrollOffset = preview.restoreScrollOffset
        switch preview.style {
        case .sheet:
            host.modalPresentationStyle = .pageSheet
            host.sheetPresentationController?.detents = [.large()]
        case .fullScreen:
            // Over, not instead of, the chat: `.fullScreen` takes the chat
            // page out of the window, the chat counts as gone, and the
            // gallery / player lose their Float button (no chat to float
            // into). The gallery and the player are opaque, so it looks the
            // same.
            host.modalPresentationStyle = .overFullScreen
        }
        top.present(host, animated: true)
        return host
    }

    /// [G12] Presents a preview controller over the app as a chat would (the
    /// chat's QuickLook for documents, with its Float button).
    func presentController(_ controller: UIViewController) {
        guard let top = appTopController() else { return }
        controller.modalPresentationStyle = .overFullScreen
        top.present(controller, animated: true)
    }

    /// [G12] The view of whatever the app window presents on top (the
    /// preview a Float button was pressed in).
    func topPresentedView() -> UIView? {
        guard let top = appTopController(), top.presentingViewController != nil else { return nil }
        return top.view
    }

    private func appTopController() -> UIViewController? {
        let scene = window?.windowScene ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        let main = scene?.windows.first { !($0 is FloatingHostWindow) && $0.windowLevel == .normal && !$0.isHidden }
        guard var top = main?.rootViewController else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }

    private func keyboardChanged(endFrame: CGRect?) {
        let store = FloatingWindowStore.shared
        guard let endFrame else {
            withAnimation(.easeOut(duration: 0.25)) { store.setKeyboardHeight(0) }
            return
        }
        // Screen coordinates → this full-screen window's coordinates (the
        // same thing until the window exists).
        let bounds = window?.bounds ?? UIScreen.main.bounds
        let local = window.map { $0.convert(endFrame, from: $0.screen.coordinateSpace) } ?? endFrame
        let overlap = bounds.intersection(local)
        let height = overlap.isNull || local.minY >= bounds.maxY ? 0 : bounds.maxY - local.minY
        // A floating / undocked iPad keyboard does not reach the bottom edge:
        // nothing to move out of the way of.
        let docked = local.maxY >= bounds.maxY - 1
        withAnimation(.easeOut(duration: 0.25)) {
            store.setKeyboardHeight(docked ? max(0, height) : 0)
        }
    }
}

/// [G10] Hosts a content's own preview presented from an icon, and reports
/// when it has been dismissed (by its own close button, a swipe or a float).
final class FloatingOriginalHostingController: UIHostingController<AnyView> {
    private let onWillDismiss: (UIView) -> Void
    private let onDismissed: () -> Void
    private var reported = false
    /// [G12] Where to scroll the preview once it has laid out (a document).
    var restoreScrollOffset: CGPoint?

    init(rootView: AnyView, onWillDismiss: @escaping (UIView) -> Void, onDismissed: @escaping () -> Void) {
        self.onWillDismiss = onWillDismiss
        self.onDismissed = onDismissed
        super.init(rootView: rootView)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let offset = restoreScrollOffset {
            restoreScrollOffset = nil
            FloatingScrollState.restore(offset, in: view)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isBeingDismissed { onWillDismiss(view) }
    }

    @available(*, unavailable)
    @MainActor required dynamic init?(coder aDecoder: NSCoder) { fatalError() }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard !reported, isBeingDismissed || presentingViewController == nil else { return }
        reported = true
        onDismissed()
    }
}
