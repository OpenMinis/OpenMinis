//
//  UserAskBannerQueue.swift
//  Minis - home screen (session list, navigation, settings entry)
//
//  [FEAT-261030-08] The in-app ask banner's rules, as one pure state machine:
//  which user_ask waiting for an answer is bannered, when, for how long, and
//  what comes next. No SwiftUI, no stores: MinisTests/Standalone/
//  UserAskBannerQueueTests.swift compiles the block below as it ships.
//  The view and the wiring are UserAskBannerCenter / UserAskBannerView.
//

import Foundation

// BEGIN UserAskBannerQueue
/// One banner at a time, strictly first come, first served.
///
/// - The banner on screen keeps its place until it ENDS: answered or swiped
///   away, its 5 seconds run out, or the ask is resolved elsewhere (answered
///   in the chat or a notification, timed out, replaced by a new user
///   message, the chat stopped). An ask arriving meanwhile only joins the
///   queue (the "+N" count); it never replaces, refreshes or collapses the
///   banner the user may be working in.
/// - The next one comes up `gap` seconds after the previous one ended, so a
///   tap meant for the old banner does not land on the new one.
/// - Every ask is bannered once. One whose banner ended by itself (5 s, a
///   swipe) is NOT queued again: it keeps waiting, and the sidebar's badge
///   (UserAskPendingIndex) shows it.
/// - The next question of the same ask (q1 answered, q2 open) is not a new
///   arrival: the banner moves on to it in place.
/// - Never bannered: an ask for the chat on screen (its card is right
///   there), anything while the app is in the background (the system
///   notification takes over), and nothing NEW comes up while the keyboard
///   is up (the user is typing) - it comes up once the keyboard is down.
/// - The 5 seconds belong to the banner on screen, and they stop while it is
///   expanded (long press: the answer panel), resuming when it collapses.
struct UserAskBannerQueue: Equatable {
    struct Item: Equatable {
        var requestId: String
        /// The ask's own session.
        var sessionId: String
        /// Where a tap goes: the session itself, or a sub agent's parent.
        var targetSessionId: String
        /// The question the banner shows (the first one not yet submitted).
        var questionIndex: Int
        /// When the ask arrived; the queue's order.
        var arrivedAt: Double
    }

    struct Context: Equatable {
        /// Sessions whose chat is on screen now.
        var viewing: Set<String> = []
        var keyboardUp = false
        var background = false
    }

    enum Phase: Equatable {
        case idle
        /// Leaves at `deadline` unless expanded first.
        case showing(deadline: Double)
        /// The answer panel is open; the countdown is paused with this left.
        case expanded(remaining: Double)
    }

    enum Event: Equatable {
        /// The asks waiting for an answer, as they are now.
        case asks([Item])
        case context(Context)
        /// Time passing (the countdown, the gap between banners).
        case tick
        case expand
        case collapse
        /// Swiped away: it keeps waiting, it is not bannered again.
        case swipe
        /// Tapped: the chat opens on its card.
        case tap
    }

    static let showSeconds: Double = 5
    static let gap: Double = 0.3
    /// After the panel collapses, at least this long before it leaves.
    static let minAfterCollapse: Double = 1

    private(set) var current: Item?
    private(set) var phase: Phase = .idle
    /// Waiting their turn, in arrival order.
    private(set) var queue: [Item] = []
    /// Bannered (or handed to the system notification) once already.
    private(set) var done: Set<String> = []
    private(set) var context = Context()
    /// No new banner before this (the gap after the last one ended).
    private(set) var nextShowAt: Double = 0

    /// The "+N" next to the banner.
    var waitingCount: Int { queue.count }
    var isExpanded: Bool { if case .expanded = phase { return true }; return false }

    /// Whether an ask may be bannered in this context at all.
    static func shouldBanner(_ item: Item, context: Context) -> Bool {
        !context.background && !context.keyboardUp && !isViewed(item, context: context)
    }

    static func isViewed(_ item: Item, context: Context) -> Bool {
        context.viewing.contains(item.targetSessionId) || context.viewing.contains(item.sessionId)
    }

    /// The next moment `tick` has something to do. nil: nothing to wait for.
    var nextWake: Double? {
        if case .showing(let deadline) = phase { return deadline }
        if current == nil, !queue.isEmpty { return nextShowAt }
        return nil
    }

    mutating func handle(_ event: Event, now: Double) {
        switch event {
        case .asks(let live): reconcile(live, now: now)
        case .context(let c): context = c
        case .tick: break
        case .expand:
            if case .showing(let deadline) = phase { phase = .expanded(remaining: max(0, deadline - now)) }
        case .collapse:
            if case .expanded(let left) = phase { phase = .showing(deadline: now + max(left, Self.minAfterCollapse)) }
        case .swipe, .tap:
            endCurrent(now: now)
        }
        applyContext(now: now)
        if case .showing(let deadline) = phase, now >= deadline { endCurrent(now: now) }
        promote(now: now)
    }

    private mutating func reconcile(_ live: [Item], now: Double) {
        let byId = Dictionary(live.map { ($0.requestId, $0) }, uniquingKeysWith: { a, _ in a })
        if let c = current {
            if let fresh = byId[c.requestId] {
                // The next question of the same ask: in place, with its own 5 s.
                if fresh.questionIndex != c.questionIndex {
                    current?.questionIndex = fresh.questionIndex
                    if case .showing = phase { phase = .showing(deadline: now + Self.showSeconds) }
                }
                current?.targetSessionId = fresh.targetSessionId
            } else {
                endCurrent(now: now)  // resolved elsewhere
            }
        }
        // Resolved while waiting: skipped, never bannered.
        queue = queue.compactMap { byId[$0.requestId] }
        let known = Set(queue.map(\.requestId)).union(current.map { [$0.requestId] } ?? [])
        let arrivals = live
            .filter { !known.contains($0.requestId) && !done.contains($0.requestId) }
            .sorted { $0.arrivedAt != $1.arrivedAt ? $0.arrivedAt < $1.arrivedAt : $0.requestId < $1.requestId }
        queue += arrivals
        // Forget what is resolved, so the set does not grow for ever.
        done = done.filter { byId[$0] != nil }
    }

    private mutating func applyContext(now: Double) {
        if context.background {
            // The system notification has them now; none comes back as a
            // banner on the return.
            if let c = current { done.insert(c.requestId) }
            current = nil
            phase = .idle
            queue.forEach { done.insert($0.requestId) }
            queue = []
            return
        }
        if let c = current, Self.isViewed(c, context: context) { endCurrent(now: now) }
        for item in queue where Self.isViewed(item, context: context) { done.insert(item.requestId) }
        queue.removeAll { Self.isViewed($0, context: context) }
    }

    private mutating func endCurrent(now: Double) {
        guard let c = current else { return }
        done.insert(c.requestId)
        current = nil
        phase = .idle
        nextShowAt = now + Self.gap
    }

    private mutating func promote(now: Double) {
        guard current == nil, now >= nextShowAt, !context.keyboardUp, !context.background,
              let i = queue.firstIndex(where: { Self.shouldBanner($0, context: context) }) else { return }
        current = queue.remove(at: i)
        phase = .showing(deadline: now + Self.showSeconds)
    }
}
// END UserAskBannerQueue
