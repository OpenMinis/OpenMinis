//
//  HomeListDragGuard.swift
//  Minis - home screen (session list, navigation, settings entry)
//
//  [FIX-261018-18] Hold the home list's data still while a drag and drop
//  is in flight.
//
//  Organizer crash point Bm8-03xOOcGk0wBOipoAmn (1.16 (4), iPad16,3, iOS
//  26.6.1): NSInternalInconsistencyException "Invalid parameter not
//  satisfying: cell != nil" in -[_UICollectionViewDragAndDropController
//  beginReorderingForItemAtIndexPath:cell:] (_UICollectionViewDragAndDropController.m:200,
//  read from the matching UIKitCore), reached from
//  -[_UICollectionViewDragDestinationController _reorderingDisplayLinkDidTick].
//  No app frames.
//
//  While a drag is over a collection view, UIKit's reorder timer starts the
//  reorder for the drag's ORIGINAL source index path and asserts that its
//  cell exists. The home list's rows are `.draggable` (a chat onto a group
//  card), and the list re-diffs about once a second while any chat streams
//  (rows sorted by updatedAt move), so a drag that leaves the list and comes
//  back - on iPad the chat pane is right next to it - finds the source index
//  path pointing at a row that moved or is off screen: no cell, abort. The
//  same assertion is reported for SwiftUI drag and drop between lists on the
//  Apple forums (thread 722890).
//
//  The fix uses public API only: `UICollectionView.hasActiveDrag` /
//  `hasActiveDrop`. While either is true anywhere in the app, the home list's
//  refresh waits and runs once the drag has ended, so the rows UIKit is
//  dragging stay where UIKit thinks they are.
//

import UIKit

@MainActor
enum HomeListDragGuard {
    /// Poll interval while a drag is in flight.
    static let pollInterval: TimeInterval = 0.4
    /// Never hold the list back longer than this: a drag state that never
    /// clears must not freeze the home list for good.
    static let maxDeferral: TimeInterval = 120

    private static var pending: [String: () -> Void] = [:]
    private static var deferredSince: Date?
    private static var pollScheduled = false

    /// True while any collection view in the app has a drag or drop session.
    static func isDragInFlight() -> Bool {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows where Self.hasActiveDragOrDrop(in: window) {
                return true
            }
        }
        return false
    }

    private static func hasActiveDragOrDrop(in view: UIView) -> Bool {
        if let cv = view as? UICollectionView {
            // A collection view's cells never host another list that matters
            // here; do not walk into them.
            return cv.hasActiveDrag || cv.hasActiveDrop
        }
        for sub in view.subviews where Self.hasActiveDragOrDrop(in: sub) {
            return true
        }
        return false
    }

    /// Runs `work` now when no drag is in flight; otherwise keeps the latest
    /// `work` per key and runs it once the drag has ended (or after
    /// `maxDeferral`).
    static func runWhenNoDrag(_ key: String, _ work: @escaping () -> Void) {
        guard isDragInFlight() else { work(); return }
        if pending.isEmpty {
            deferredSince = Date()
            AppLogger(category: "HomeList").info("[DragGuard] drag in flight — home list refresh held until it ends")
        }
        pending[key] = work
        schedulePoll()
    }

    private static func schedulePoll() {
        guard !pollScheduled else { return }
        pollScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval) {
            MainActor.assumeIsolated { poll() }
        }
    }

    private static func poll() {
        pollScheduled = false
        guard !pending.isEmpty else { return }
        let waited = deferredSince.map { Date().timeIntervalSince($0) } ?? 0
        if isDragInFlight(), waited < maxDeferral {
            schedulePoll()
            return
        }
        AppLogger(category: "HomeList").info("[DragGuard] releasing held refresh after \(String(format: "%.1f", waited))s")
        let work = pending
        pending = [:]
        deferredSince = nil
        for key in work.keys.sorted() { work[key]?() }
    }
}
