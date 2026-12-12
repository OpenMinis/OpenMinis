//
//  SidebarEdgeSwipe.swift
//  Minis
//
//  [FIX-261025-20] A swipe in from the leading edge brings back the hidden
//  list column in two columns, where the system's own swipe is missing.
//  [FEAT-261025-04] So does a leading-to-trailing drag on the chat body.
//

import SwiftUI
import UIKit

private let log = AppLogger(category: "SidebarEdgeSwipe")

/// [FIX-261025-20] With the list column hidden (the sidebar button), a swipe
/// in from the window's leading edge shows it again - what the sidebar
/// button does, through the same stored visibility.
///
/// The split view controller has its own edge swipe, and on iPad it works
/// (checked on the simulator in both orientations). On iPhone Duo's inner
/// screen it does not respond, so this one stands in for it: it waits for
/// every other screen-edge swipe to fail first - the split view's own, a
/// navigation pop - and only then begins. Where the system's swipe works it
/// therefore never acts, and on iPad nothing changes.
///
/// It only begins while the split view shows the detail alone (displayMode
/// secondaryOnly, not collapsed): never in one column, where the leading
/// edge is the stack's back swipe, and never while the columns are side by
/// side, where the resize grip is. The leading edge is the left one, or the
/// right one right-to-left.
///
/// [FEAT-261025-04] A drag across the chat body does the same, under the same
/// conditions, through the same reveal - one state, one animation; a touch
/// that both could take goes to the edge swipe first. It starts only on the
/// message list itself and only within 30 degrees of the trailing direction,
/// so the list's vertical scrolling keeps every steeper drag. Never on
/// something that drags or scrolls sideways itself: a nested scroll view
/// that can scroll sideways (code block, table, image strip), anything
/// marked with `SidebarSwipeExclusion` (the ask-user card), editable or
/// selected text, or while a long press is underway (text selection,
/// context menus). Message text is a scroll view too, one that cannot
/// scroll sideways, so it does start the drag. The composer,
/// voice panel and tool preview sit outside the list, so they never start it;
/// neither does an empty chat, whose list is under a tap-to-dismiss layer.
///
/// It reveals at a threshold rather than following the finger: the split
/// view has no public way to drive its column transition interactively,
/// and the column's background and bar live in UIKit's private containers
/// (moving the column's own view left them behind on the simulator).
///
/// Installed on the split view controller's view by a zero-size view in the
/// detail column; holds only the storage binding (the stale ContentView copy
/// crash family).
struct SidebarEdgeSwipe: UIViewRepresentable {
    let stored: Binding<String>

    /// How far in, or how fast, the swipe must go before the column shows.
    static let revealDistance: CGFloat = 40
    static let revealVelocity: CGFloat = 400
    /// A drag on the body must start within this angle of the trailing
    /// direction (tan 30 degrees: sideways at least ~1.7x its vertical move).
    static let bodyMaxSlope: CGFloat = 0.577

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var stored: Binding<String>
        weak var recognizer: UIScreenEdgePanGestureRecognizer?
        weak var bodyRecognizer: UIPanGestureRecognizer?
        weak var split: UISplitViewController?
        private var revealed = false

        init(stored: Binding<String>) {
            self.stored = stored
        }

        func install(from view: UIView) {
            var responder: UIResponder? = view
            var found: UISplitViewController?
            while let r = responder {
                if let s = (r as? UIViewController)?.splitViewController { found = s; break }
                responder = r.next
            }
            guard let split = found, split !== self.split else { return }
            uninstall()
            let edge = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handle(_:)))
            edge.edges = Self.leadingEdge(of: split.view)
            edge.delegate = self
            split.view.addGestureRecognizer(edge)
            let body = UIPanGestureRecognizer(target: self, action: #selector(handleBody(_:)))
            body.delegate = self
            body.cancelsTouchesInView = true
            split.view.addGestureRecognizer(body)
            self.split = split
            recognizer = edge
            bodyRecognizer = body
        }

        func uninstall() {
            if let recognizer { recognizer.view?.removeGestureRecognizer(recognizer) }
            if let bodyRecognizer { bodyRecognizer.view?.removeGestureRecognizer(bodyRecognizer) }
            recognizer = nil
            bodyRecognizer = nil
            split = nil
        }

        /// Sign that turns a horizontal value into "toward the trailing side".
        private func inwardSign(_ view: UIView) -> CGFloat {
            view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1
        }

        private var listHidden: Bool {
            guard let split, UIApplication.shared.applicationState == .active else { return false }
            return !split.isCollapsed && split.displayMode == .secondaryOnly
        }

        static func leadingEdge(of view: UIView) -> UIRectEdge {
            view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? .right : .left
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let split, listHidden else { return false }
            if let edge = gestureRecognizer as? UIScreenEdgePanGestureRecognizer {
                // The layout direction can change while installed.
                edge.edges = Self.leadingEdge(of: split.view)
                revealed = false
                return true
            }
            guard gestureRecognizer === bodyRecognizer, let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: split.view)
            let t = pan.translation(in: split.view)
            // Direction from the velocity, or the movement so far if it is still.
            let dx = (abs(v.x) + abs(v.y) > 1 ? v.x : t.x) * inwardSign(split.view)
            let dy = abs(v.x) + abs(v.y) > 1 ? v.y : t.y
            guard dx > 0, abs(dy) <= dx * SidebarEdgeSwipe.bodyMaxSlope else { return false }
            guard !Self.longPressUnderway(from: pan.view?.hitTest(pan.location(in: pan.view), with: nil)) else { return false }
            revealed = false
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldReceive touch: UITouch) -> Bool {
            guard gestureRecognizer === bodyRecognizer else { return true }
            guard listHidden, let touched = touch.view else { return false }
            return Self.bodyCanStart(at: touch.location(in: nil), on: touched)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
            // Any edge swipe (this one, the split view's, a navigation pop)
            // gets a touch it could take before the body drag does.
            return other is UIScreenEdgePanGestureRecognizer && other !== gestureRecognizer
        }

        /// The body drag watches alongside the list's own scrolling until it
        /// begins (then stops the list, below).
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            gestureRecognizer === bodyRecognizer && other.view is NoAnimationCollectionView
                && other === (other.view as? UIScrollView)?.panGestureRecognizer
        }

        /// [FEAT-261025-04] True when a touch on `view` (window point `point`)
        /// is on the message list's own surface: not inside a nested scroll
        /// view that scrolls sideways, an exclusion marker, or editable /
        /// selected text.
        static func bodyCanStart(at point: CGPoint, on view: UIView) -> Bool {
            var list: NoAnimationCollectionView?
            var v: UIView? = view
            while let current = v {
                if let cv = current as? NoAnimationCollectionView { list = cv; break }
                if current is UITextField || current is SidebarSwipeExclusion.Marker { return false }
                if let scroll = current as? UIScrollView, Self.scrollsSideways(scroll) { return false }
                if let text = current as? UITextView, text.isEditable || text.selectedRange.length > 0 { return false }
                v = current.superview
            }
            guard let list else { return false }
            // SwiftUI content is not made of views, so a scroll view or a
            // marker hosted in the touched cell may not be an ancestor of the
            // touch: test the point against them too.
            guard let cell = list.visibleCells.first(where: { $0.bounds.contains($0.convert(point, from: nil)) }) else { return true }
            return !Self.covers(cell.contentView, point)
        }

        private static func covers(_ view: UIView, _ point: CGPoint) -> Bool {
            for sub in view.subviews where !sub.isHidden && sub.alpha > 0.01 {
                let inside = sub.bounds.contains(sub.convert(point, from: nil))
                if inside, sub is SidebarSwipeExclusion.Marker || (sub as? UIScrollView).map(scrollsSideways) == true { return true }
                if covers(sub, point) { return true }
            }
            return false
        }

        private static func scrollsSideways(_ scroll: UIScrollView) -> Bool {
            scroll.isScrollEnabled && scroll.contentSize.width > scroll.bounds.width + 1
        }

        private static func longPressUnderway(from view: UIView?) -> Bool {
            var v = view
            while let current = v {
                if current.gestureRecognizers?.contains(where: {
                    $0 is UILongPressGestureRecognizer && ($0.state == .began || $0.state == .changed)
                }) == true { return true }
                v = current.superview
            }
            return false
        }

        @objc func handleBody(_ pan: UIPanGestureRecognizer) {
            guard let view = pan.view else { return }
            if pan.state == .began, let list = Self.list(under: pan, in: view) {
                // Stop the vertical scroll that started alongside.
                list.panGestureRecognizer.isEnabled = false
                list.panGestureRecognizer.isEnabled = true
            }
            guard !revealed, pan.state == .changed || pan.state == .ended else { return }
            let sign = inwardSign(view)
            let inward = pan.translation(in: view).x * sign
            let speed = pan.velocity(in: view).x * sign
            guard inward >= SidebarEdgeSwipe.revealDistance
                    || (pan.state == .ended && speed >= SidebarEdgeSwipe.revealVelocity) else { return }
            reveal("body drag", inward: inward, speed: speed)
        }

        private static func list(under pan: UIPanGestureRecognizer, in view: UIView) -> NoAnimationCollectionView? {
            var v = view.hitTest(pan.location(in: view), with: nil)
            while let current = v {
                if let cv = current as? NoAnimationCollectionView { return cv }
                v = current.superview
            }
            return nil
        }

        /// The one reveal both swipes share.
        private func reveal(_ source: String, inward: CGFloat, speed: CGFloat) {
            revealed = true
            log.info("\(source) shows the list column (inward=\(Int(inward)) speed=\(Int(speed)))")
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            let visibility = ContentView.columnVisibilityBinding(stored)
            withAnimation(.easeOut(duration: 0.3)) {
                visibility.wrappedValue = .all
            }
        }

        @objc func handle(_ edge: UIScreenEdgePanGestureRecognizer) {
            guard let view = edge.view, !revealed else { return }
            switch edge.state {
            case .changed, .ended:
                let sign: CGFloat = edge.edges == .right ? -1 : 1
                let inward = edge.translation(in: view).x * sign
                let speed = edge.velocity(in: view).x * sign
                guard inward >= SidebarEdgeSwipe.revealDistance
                        || (edge.state == .ended && speed >= SidebarEdgeSwipe.revealVelocity) else { return }
                reveal("edge swipe", inward: inward, speed: speed)
            default:
                break
            }
        }
    }

    final class AnchorView: UIView {
        var onWindow: ((UIView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            // The split view controller is reachable once the column is in
            // its hierarchy; on the next turn, never inside a SwiftUI update.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                self.onWindow?(self)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(stored: stored)
    }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.isHidden = true
        let coordinator = context.coordinator
        view.onWindow = { [weak coordinator] anchor in coordinator?.install(from: anchor) }
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        context.coordinator.stored = stored
    }

    static func dismantleUIView(_ uiView: AnchorView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: AnchorView, context: Context) -> CGSize? {
        .zero
    }
}

/// [FEAT-261025-04] Marks a view's area as one the body drag that shows the
/// list column must not start on - for content that takes drags itself but
/// has no scroll view of its own to tell by (the ask-user card).
struct SidebarSwipeExclusion: UIViewRepresentable {
    final class Marker: UIView {}

    func makeUIView(context: Context) -> Marker {
        let marker = Marker()
        marker.isUserInteractionEnabled = false
        marker.backgroundColor = .clear
        return marker
    }

    func updateUIView(_ uiView: Marker, context: Context) {}
}
