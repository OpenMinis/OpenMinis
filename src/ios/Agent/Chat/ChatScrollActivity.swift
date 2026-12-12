import Foundation
import QuartzCore

// [T-scroll-sync-defer] Work that is not urgent but costs a frame or more on the
// main thread (the home list re-diffing 2000+ rows after an iCloud batch, a chat
// reload) used to land in the middle of a fling: on device every 50-90 ms
// dropped frame while flicking coincided with an inbound sync apply or the
// home list refresh it triggered. Callers route such work through here; it runs
// at once while the chat list is still, and otherwise once the list has been
// still for `quietInterval`. Same key coalesces (the latest closure wins).
//
// "Moving" is derived from the last user-driven scroll callback rather than a
// begin/end flag, so a list torn down mid-fling can never leave it stuck on.
// BEGIN ChatScrollActivity
@MainActor
enum ChatScrollActivity {
    static let quietInterval: CFTimeInterval = 0.3
    static var clock: () -> CFTimeInterval = { CACurrentMediaTime() }
    private static var lastMovedAt: CFTimeInterval = -.infinity
    private(set) static var pending: [String: () -> Void] = [:]
    private static var drainScheduled = false

    /// Called from the chat list's `scrollViewDidScroll` while the user drags or it decelerates.
    static func noteMoving() { lastMovedAt = clock() }

    static var isMoving: Bool { clock() - lastMovedAt < quietInterval }

    static func runWhenStill(_ key: String, _ work: @escaping () -> Void) {
        guard isMoving else { work(); return }
        pending[key] = work
        scheduleDrain()
    }

    private static func scheduleDrain() {
        guard !drainScheduled else { return }
        drainScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + quietInterval) {
            MainActor.assumeIsolated { drain() }
        }
    }

    /// Runs everything held back once the list is still; re-arms while it keeps moving.
    static func drain() {
        drainScheduled = false
        guard !pending.isEmpty else { return }
        if isMoving { scheduleDrain(); return }
        let work = pending
        pending = [:]
        for key in work.keys.sorted() { work[key]?() }
    }
}
// END ChatScrollActivity
