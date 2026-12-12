//
//  UnreadSectionModel.swift
//  Minis - home screen (session list, navigation, settings entry)
//
//  [FEAT-261024-04] State of the home list's Unread section: its settings,
//  the unread snapshot the list is laid out from, and the coalescer that
//  hands that snapshot to the list in animated batches.
//
//  Map of the ContentView files: ContentView/ContentView.swift.
//

import Combine
import SwiftUI
import UIKit

private let logger = AppLogger(category: "UnreadSection")

/// The unread chats (id -> unreadAt) the list is laid out from, and
/// [FEAT-261025-01] the read ones still kept in the section (id -> readAt).
struct UnreadSnapshot: Equatable {
    var unread: [String: Date] = [:]
    var readAt: [String: Date] = [:]
    /// [FEAT-261107-09] Recent mode: last local activity per chat, and the
    /// chats running now. Empty in Unread mode.
    var activeAt: [String: Date] = [:]
    var running: Set<String> = []
    /// [FEAT-261028-02] Pinned chats plus group cards above the date buckets,
    /// as last reported by the list; the section shows only above
    /// `UnreadPartition.enableAbove`. Batched like the rest, so crossing the
    /// threshold brings the section in or out as one animated batch.
    var aboveFold: Int = 0

    /// What the section would show: nothing while too few rows sit above it.
    var aboveFoldAllows: Bool { UnreadPartition.aboveFoldAllows(aboveFold) }
}

/// Owns everything the Unread section needs besides the sessions themselves.
///
/// Why the list does not read SessionBadgeStore directly: a change in it is a
/// structural change of the List (a mirror row comes into or leaves the
/// section), and the design (section 10) wants those batched and animated -
/// several completions landing together become one batch, a change made
/// while the user scrolls waits until the scroll ends, and a change made
/// while the list is covered by a chat is applied without animation. So the store's changes go through
/// `scheduleApply`, and the list only ever sees `snapshot`, assigned once per
/// batch on the main thread ([FIX-261023-02] rule 1: one source of truth).
///
/// Rows still read their red dot live from the store, so both rows of a chat
/// lose it the moment it is read, in the cell. [FEAT-261025-01] The mirror
/// row then stays, read, and drops below the unread rows with the next batch;
/// [FIX-261030-18] it leaves 15 minutes after the read (the store's expiry
/// timer, or the sweep at a return to the foreground or a cold start),
/// running or not. [FEAT-261024-06] The chat's
/// own row never moves for any of this.
@MainActor
final class UnreadSectionModel: ObservableObject {
    static let shared = UnreadSectionModel()

    static let enabledKey = "unreadSectionEnabled"
    static let maxVisibleKey = "unreadSectionMaxVisible"
    static let collapsedKey = "unreadSectionCollapsed"
    /// [FEAT-261028-02] The last count, so a cold start lays the list out
    /// with the section already in or out.
    static let aboveFoldKey = "unreadSectionAboveFold"
    static let sizeChoices = [3, 5, 10]

    /// Settings > Appearance > Show Unread Section. On by default.
    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            logger.info("[Unread] section enabled=\(isEnabled)")
        }
    }

    /// Settings > Appearance > Unread Section Size (3 / 5 / 10).
    @Published var maxVisible: Int {
        didSet { UserDefaults.standard.set(maxVisible, forKey: Self.maxVisibleKey) }
    }

    /// The header's fold. Saved on this device only.
    @Published var isCollapsed: Bool {
        didSet { UserDefaults.standard.set(isCollapsed, forKey: Self.collapsedKey) }
    }

    /// "Show N More" for this run only; a search or relaunch resets it.
    @Published var showAll = false

    /// What the list lays the section out from. Written only by `apply`.
    @Published private(set) var snapshot: UnreadSnapshot

    /// [FEAT-261028-02] What the list last counted above the date buckets
    /// (pinned chats, group cards). Reaches `snapshot` with the next batch.
    private(set) var reportedPinned = 0
    private(set) var reportedGroups = 0
    private var reportedAboveFold: Int {
        #if DEBUG
        if let debugAboveFoldOverride { return debugAboveFoldOverride }
        #endif
        return reportedPinned + reportedGroups
    }

    #if DEBUG
    /// [FEAT-261107-09] Debug server only (debug.unread.setSettings
    /// aboveFoldOverride): use this count instead of the list's, to show the
    /// enableAbove gate on a device whose real pinned chats and groups are
    /// not to be touched. nil: the real count. Never saved.
    var debugAboveFoldOverride: Int? {
        didSet { if debugAboveFoldOverride != oldValue { scheduleApply() } }
    }
    #endif

    private let badgeStore = SessionBadgeStore.shared
    private var storeSink: AnyCancellable?
    private var lifecycleObservers: [NSObjectProtocol] = []

    /// Set on entering the background, consumed by the next activation: a
    /// return to the foreground, not an inactive blip (a pulled-down
    /// Notification Center, an alert).
    private var wentBackground = false

    /// The home list's scroll view, found by `UnreadListProbe`: tells whether
    /// the user is scrolling and whether the list is on screen at all.
    weak var listScrollView: UIScrollView?

    // Coalescer: 200 ms after the last change, at most 500 ms after the
    // first, never during a scroll for longer than 1.5 s, and never on top
    // of the previous batch's animation.
    static let debounce: TimeInterval = 0.2
    static let maxWait: TimeInterval = 0.5
    static let maxScrollDeferral: TimeInterval = 1.5
    static let animationTime: TimeInterval = 0.4
    private var firstPendingAt: Date?
    private var scrollDeferredSince: Date?
    private var animatingUntil = Date.distantPast
    private var pendingWork: DispatchWorkItem?

    /// Chats that came in while the list was covered: highlighted when it is
    /// back on screen, up to five.
    private var pendingFlashIds: [String] = []

    private init() {
        let d = UserDefaults.standard
        isEnabled = d.object(forKey: Self.enabledKey) as? Bool ?? true
        let size = d.integer(forKey: Self.maxVisibleKey)
        maxVisible = Self.sizeChoices.contains(size) ? size : 5
        isCollapsed = d.bool(forKey: Self.collapsedKey)
        // [FEAT-261028-02] Until the list counts, assume what it counted last
        // time (all of it as groups: only the sum matters).
        reportedGroups = d.integer(forKey: Self.aboveFoldKey)
        // Cold start: the first frame is laid out from the saved unread set
        // directly, so the section does not fly in after launch.
        // [FEAT-261025-01] The store has swept the read rows for this cold
        // start already: expired ones are simply not there.
        snapshot = Self.currentSnapshot(SessionBadgeStore.shared, aboveFold: reportedGroups)
        storeSink = badgeStore.objectWillChange.sink { [weak self] _ in
            // willChange: the new values are readable on the next turn.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.scheduleApply() }
            }
        }
        // [FIX-261030-18] Running no longer matters to read rows: they leave
        // 15 minutes after the read, on the store's expiry timer.
        let nc = NotificationCenter.default
        lifecycleObservers.append(nc.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.wentBackground = true }
        })
        lifecycleObservers.append(nc.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.wentBackground else { return }
                self.wentBackground = false
                self.returnedToForeground(trigger: "foreground")
            }
        })
    }

    private static func currentSnapshot(_ store: SessionBadgeStore, aboveFold: Int) -> UnreadSnapshot {
        guard UnreadPartition.mode == .recent else {
            return UnreadSnapshot(unread: store.unreadTimestamps, readAt: store.readTimestamps, aboveFold: aboveFold)
        }
        // [FEAT-261107-09] The Recent section reads activity and running
        // instead of the kept read rows.
        return UnreadSnapshot(unread: store.unreadTimestamps, activeAt: store.activeTimestamps,
                              running: store.runningIds, aboveFold: aboveFold)
    }

    // MARK: - Above the fold (FEAT-261028-02)

    /// The home list's count of pinned chats (outside groups) and group
    /// cards, from its grouping pass. Called outside search and select mode
    /// only, so a search result does not flip the section. A change goes
    /// through the batch (200 ms), so a count that crosses the threshold and
    /// back within it changes nothing on screen.
    func reportAboveFold(pinned: Int, groups: Int) {
        guard pinned != reportedPinned || groups != reportedGroups else { return }
        let wasAllowed = UnreadPartition.aboveFoldAllows(reportedAboveFold)
        reportedPinned = pinned
        reportedGroups = groups
        UserDefaults.standard.set(pinned + groups, forKey: Self.aboveFoldKey)
        let allowed = UnreadPartition.aboveFoldAllows(reportedAboveFold)
        if allowed != wasAllowed {
            logger.info("[Unread] above-fold pinned=\(pinned) groups=\(groups) -> section \(allowed ? "allowed" : "off")")
        }
        scheduleApply()
    }

    // MARK: - Read rows (FEAT-261025-01)

    /// Back from the background (and, via the store's init, a cold start):
    /// read rows whose 15 minutes passed while away leave at once.
    /// [FIX-261030-18] In the foreground the store's expiry timer removes
    /// them on time. Either removal goes through the usual batch, so on
    /// screen it fades and collapses.
    func returnedToForeground(trigger: String) {
        badgeStore.sweepRead(trigger: trigger)
        // [FIX-261028-10] And marks on sub agents' or deleted chats go.
        badgeStore.purgeHiddenUnread(trigger: trigger)
        // [FEAT-261107-09] Recent members whose hour passed while away.
        badgeStore.sweepRecent(trigger: trigger)
        scheduleApply()
    }

    // MARK: - Coalescer

    func scheduleApply() {
        let now = Date()
        if firstPendingAt == nil { firstPendingAt = now }
        var at = min(now.addingTimeInterval(Self.debounce),
                     (firstPendingAt ?? now).addingTimeInterval(Self.maxWait))
        at = max(at, animatingUntil)
        schedule(at: at)
    }

    private func schedule(at date: Date) {
        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.applyNow() }
        }
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, date.timeIntervalSinceNow), execute: work)
    }

    private var isUserScrolling: Bool {
        guard let sv = listScrollView else { return false }
        return sv.isTracking || sv.isDragging || sv.isDecelerating
    }

    /// The list is on screen: on iPhone a pushed chat takes the list out of
    /// the window. Unknown (no probe yet) counts as on screen.
    var isListOnScreen: Bool {
        guard let sv = listScrollView else { return true }
        return sv.window != nil && UIApplication.shared.applicationState != .background
    }

    private func applyNow() {
        pendingWork = nil
        // [FEAT-261028-02] With the section off for too few rows above it,
        // read rows are not kept either: a chat read meanwhile does not come
        // back dimmed when the section turns on. Its dot and unread state are
        // untouched. The store's change schedules the next batch.
        if !UnreadPartition.aboveFoldAllows(reportedAboveFold), !badgeStore.readTimestamps.isEmpty {
            badgeStore.releaseRead(Set(badgeStore.readTimestamps.keys), reason: "above-fold")
        }
        let target = Self.currentSnapshot(badgeStore, aboveFold: reportedAboveFold)
        guard target != snapshot else {
            firstPendingAt = nil
            scrollDeferredSince = nil
            return
        }
        let onScreen = isListOnScreen
        // Moving rows under a finger loses the user's place; wait for the
        // scroll to end, up to a point. A drag-and-drop in flight holds the
        // list as well (HomeListDragGuard).
        if onScreen, isUserScrolling || HomeListDragGuard.isDragInFlight() {
            let since = scrollDeferredSince ?? Date()
            scrollDeferredSince = since
            if Date().timeIntervalSince(since) < Self.maxScrollDeferral {
                schedule(at: Date().addingTimeInterval(0.1))
                return
            }
        }
        firstPendingAt = nil
        scrollDeferredSince = nil

        let before = snapshot
        let (ops, arrivals) = Self.ops(from: before, to: target)
        let structural = UnreadListDiff.structuralCount(ops)
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        let animation = Self.animation(onScreen: onScreen, reduceMotion: reduceMotion,
                                       structuralChanges: structural)
        var transaction = Transaction(animation: animation)
        transaction.disablesAnimations = animation == nil
        withTransaction(transaction) { snapshot = target }
        animatingUntil = Date().addingTimeInterval(animation == nil ? 0 : Self.animationTime)
        logger.info("[Unread] apply unread=\(target.unread.count) read=\(target.readAt.count) " +
                    "active=\(target.activeAt.count) running=\(target.running.count) " +
                    "aboveFold=\(target.aboveFold) allowed=\(target.aboveFoldAllows) " +
                    "arrivals=\(arrivals.count) structural=\(structural) onScreen=\(onScreen) " +
                    "animation=\(Self.animationName(onScreen: onScreen, reduceMotion: reduceMotion, structuralChanges: structural))")

        guard !arrivals.isEmpty, !reduceMotion else { return }
        if onScreen {
            // After the move has landed.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                UnreadFlashStore.shared.flash(arrivals)
            }
        } else {
            pendingFlashIds = Array((arrivals + pendingFlashIds).prefix(5))
        }
    }

    /// The list came back on screen (a chat was popped off it).
    func listDidAppear() {
        // [FEAT-261025-01] What changed while it was covered (a kept chat
        // that started running in the chat just closed) is laid out now.
        scheduleApply()
        guard !pendingFlashIds.isEmpty else { return }
        let ids = pendingFlashIds
        pendingFlashIds = []
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            UnreadFlashStore.shared.flash(ids)
        }
    }

    // BEGIN UnreadSectionAnimation
    /// [FIX-261023-02] iOS 16's List already crashed on one batch update
    /// (section insert + move); the Unread section never inserts or moves a
    /// section, and [FEAT-261024-06] with mirror rows its batches are row
    /// inserts and deletes only, but iOS 16 still gets no animated batch -
    /// only the dot and the highlight. Reduce Motion: a short cross-fade. A
    /// big batch (more than 12 rows coming or going) cross-fades too.
    static func animation(onScreen: Bool, reduceMotion: Bool, structuralChanges: Int) -> Animation? {
        guard onScreen else { return nil }
        if reduceMotion || structuralChanges > 12 { return .easeInOut(duration: 0.15) }
        guard #available(iOS 17.0, *) else { return nil }
        return .spring(response: 0.35, dampingFraction: 0.85)
    }

    static func animationName(onScreen: Bool, reduceMotion: Bool, structuralChanges: Int) -> String {
        guard onScreen else { return "none(offscreen)" }
        if reduceMotion { return "fade(reduceMotion)" }
        if structuralChanges > 12 { return "fade(batch)" }
        if #available(iOS 17.0, *) { return "spring" }
        return "none(iOS16)"
    }
    // END UnreadSectionAnimation

    /// The section-10.4 ops of this batch over the Unread section and the
    /// chats' own rows ("elsewhere": they only ever get an update, their red
    /// dot), and the chats whose mirror row arrived because they turned
    /// unread in it (for the highlight, by session id). The section's order and quota are left to the partition:
    /// this names what changes, it does not lay anything out.
    static func ops(from a: UnreadSnapshot, to b: UnreadSnapshot) -> (ops: [UnreadListDiff.Op], arrivals: [String]) {
        let involved = Set(a.unread.keys).union(b.unread.keys).union(a.readAt.keys).union(b.readAt.keys)
            .union(a.activeAt.keys).union(b.activeAt.keys).union(a.running).union(b.running)
        func newestFirst(_ m: [String: Date]) -> [String] {
            m.keys.sorted {
                let ka = m[$0] ?? .distantPast, kb = m[$1] ?? .distantPast
                return ka != kb ? ka > kb : $0 < $1
            }
        }
        func model(_ s: UnreadSnapshot) -> [UnreadListDiff.Section] {
            // Unread rows first, then the kept read ones (the partition's order).
            // [FEAT-261028-02] None while too few rows sit above the section:
            // turning it on or off is row inserts or deletes plus its header,
            // in the same section 0 (FIX-261023-02: no section inserted or moved).
            // [FEAT-261107-09] Recent mode: every other member, by activity.
            var read = s.readAt.filter { s.unread[$0.key] == nil }
            for id in Set(s.activeAt.keys).union(s.running) where s.unread[id] == nil {
                read[id] = s.activeAt[id] ?? .distantPast
            }
            let rows = !s.aboveFoldAllows ? [] :
                newestFirst(s.unread).map { UnreadListDiff.Row(id: UnreadPartition.rowId(for: $0), isUnread: true) }
                + newestFirst(read).map { UnreadListDiff.Row(id: UnreadPartition.rowId(for: $0), isUnread: false) }
            return [
                UnreadListDiff.Section(id: "unread", headerVisible: !rows.isEmpty, rows: rows,
                                       unreadCount: s.unread.count),
                UnreadListDiff.Section(id: "elsewhere",
                                       rows: involved.sorted().map { UnreadListDiff.Row(id: $0, isUnread: s.unread[$0] != nil) }),
            ]
        }
        let before = model(a), after = model(b)
        let ops = (try? UnreadListDiff.diff(before: before, after: after)) ?? []
        // [FEAT-261028-02] The section turning on inserts every row it has;
        // only chats that became unread in this batch are arrivals.
        let arrivals = UnreadListDiff.arrivals(ops, before: before, after: after).map(UnreadPartition.sessionId(ofRow:))
            .filter { a.unread[$0] == nil }
        return (ops, arrivals)
    }

    // MARK: - Actions

    func toggleCollapsed() {
        withAnimation(.easeInOut(duration: 0.25)) { isCollapsed.toggle() }
    }

    func expandAll() {
        withAnimation(.easeInOut(duration: 0.2)) { showAll = true }
    }

    /// Mark All as Read with a five-second Undo. Every dot goes and
    /// [FEAT-261025-01] the mirror rows stay, read, like any other read; Undo brings back the chats that still exist with
    /// their unread times (so in their old order), except one on screen.
    func markAllRead(viewingIds: @escaping () -> Set<String>) {
        let snapshot = badgeStore.markAllRead()
        guard !snapshot.isEmpty else { return }
        UnreadUndoToast.show(
            message: AppLocalized("Marked \(snapshot.count) chats as read"),
            undoTitle: AppLocalized("Undo")
        ) { [weak self] in
            Task { @MainActor in
                // A chat deleted within the five seconds is not brought back
                // as an orphan unread entry.
                var alive: Set<String> = []
                for sid in snapshot.keys {
                    if await ChatStore.shared.sessionExists(id: sid) { alive.insert(sid) }
                }
                self?.badgeStore.restoreUnread(snapshot, excluding: viewingIds(), exists: alive.contains)
            }
        }
    }
}

/// [FEAT-261024-04] Ids whose row gets the one-off highlight after landing in
/// the Unread section. Observed only by the section's own rows.
@MainActor
final class UnreadFlashStore: ObservableObject {
    static let shared = UnreadFlashStore()
    /// id -> a token that changes on every flash of that id.
    @Published private(set) var tokens: [String: Int] = [:]
    private var next = 0

    func flash(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        var minted: [String: Int] = [:]
        for id in ids.prefix(5) {
            next += 1
            tokens[id] = next
            minted[id] = next
        }
        // Forgotten once played, so a row scrolled back on screen later (a
        // rebuilt cell) does not flash again.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                for (id, token) in minted where self.tokens[id] == token { self.tokens.removeValue(forKey: id) }
            }
        }
    }
}

/// [FEAT-261024-04] Finds the home list's scroll view (the List's
/// UICollectionView) for UnreadSectionModel: placed as the List's background,
/// it looks through its nearby ancestors for a collection view. Losing it
/// only costs the scroll deferral and the off-screen check.
struct UnreadListProbe: UIViewRepresentable {
    func makeUIView(context: Context) -> ProbeView { ProbeView() }
    func updateUIView(_ uiView: ProbeView, context: Context) {}

    final class ProbeView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let sv = self.findListScrollView() else { return }
                    let model = UnreadSectionModel.shared
                    model.listScrollView = sv
                    model.listDidAppear()
                }
            }
        }

        private func findListScrollView() -> UIScrollView? {
            var ancestor = superview
            for _ in 0..<6 {
                guard let a = ancestor else { return nil }
                if let found = Self.collectionView(in: a, depth: 4) { return found }
                ancestor = a.superview
            }
            return nil
        }

        private static func collectionView(in view: UIView, depth: Int) -> UIScrollView? {
            if let cv = view as? UICollectionView { return cv }
            if let tv = view as? UITableView { return tv }
            guard depth > 0 else { return nil }
            for sub in view.subviews {
                if let found = collectionView(in: sub, depth: depth - 1) { return found }
            }
            return nil
        }
    }
}

/// [FEAT-261024-04] "Marked N chats as read · Undo", for five seconds.
/// Window-level like MinisToast, with a button.
@MainActor
enum UnreadUndoToast {
    private static weak var current: UIView?
    private static var action: (() -> Void)?
    private static var backgroundObserver: NSObjectProtocol?

    static func show(message: String, undoTitle: String, onUndo: @escaping () -> Void) {
        dismiss(animated: false)
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) else { return }
        action = onUndo

        let label = UILabel()
        label.text = message
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .white
        label.numberOfLines = 0

        let button = UIButton(type: .system)
        button.setTitle(undoTitle, for: .normal)
        button.titleLabel?.font = .preferredFont(forTextStyle: .subheadline).withBoldTrait()
        button.setTitleColor(.systemYellow, for: .normal)
        button.addAction(UIAction { _ in
            MainActor.assumeIsolated {
                let run = action
                dismiss(animated: true)
                run?()
            }
        }, for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [label, button])
        stack.axis = .horizontal
        stack.spacing = 16
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false

        let capsule = UIView()
        capsule.backgroundColor = UIColor.black.withAlphaComponent(0.85)
        capsule.layer.cornerRadius = 18
        capsule.layer.cornerCurve = .continuous
        capsule.translatesAutoresizingMaskIntoConstraints = false
        capsule.alpha = 0
        capsule.accessibilityViewIsModal = false
        capsule.addSubview(stack)
        window.addSubview(capsule)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: capsule.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: capsule.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: capsule.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: capsule.bottomAnchor, constant: -8),
            capsule.centerXAnchor.constraint(equalTo: window.centerXAnchor),
            capsule.bottomAnchor.constraint(equalTo: window.safeAreaLayoutGuide.bottomAnchor, constant: -48),
            capsule.leadingAnchor.constraint(greaterThanOrEqualTo: window.leadingAnchor, constant: 24),
            capsule.trailingAnchor.constraint(lessThanOrEqualTo: window.trailingAnchor, constant: -24),
        ])
        current = capsule
        UIView.animate(withDuration: 0.2) { capsule.alpha = 1 }
        UIAccessibility.post(notification: .announcement, argument: message)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak capsule] in
            MainActor.assumeIsolated {
                guard let capsule, current === capsule else { return }
                dismiss(animated: true)
            }
        }
        // Gone on entering the background: the five seconds are over by the
        // time the app is back.
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak capsule] _ in
            MainActor.assumeIsolated {
                guard let capsule, current === capsule else { return }
                dismiss(animated: false)
            }
        }
    }

    static func dismiss(animated: Bool) {
        action = nil
        if let o = backgroundObserver {
            NotificationCenter.default.removeObserver(o)
            backgroundObserver = nil
        }
        guard let view = current else { return }
        current = nil
        if animated {
            UIView.animate(withDuration: 0.2, animations: { view.alpha = 0 }) { _ in view.removeFromSuperview() }
        } else {
            view.removeFromSuperview()
        }
    }
}

private extension UIFont {
    func withBoldTrait() -> UIFont {
        guard let d = fontDescriptor.withSymbolicTraits(.traitBold) else { return self }
        return UIFont(descriptor: d, size: 0)
    }
}
