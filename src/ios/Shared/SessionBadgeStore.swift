import Foundation
import Combine

/// [T-ios-badge-diag] Diagnostics for the badge/freshness path.
///
/// This subsystem cost two rounds to diagnose because it logged NOTHING: the
/// first round's conclusion came from code reading alone and fixed only half
/// the problem, and the real cause (reconcile stamping `Date()` on every
/// launch/foreground) only surfaced after grepping a 57MB device log for a
/// line that belonged to a different subsystem entirely. Every write to a
/// badge timestamp is now traceable by `grep '\[BadgeStamp\]'`, so the next
/// "why is this badge stale/fresh" question is answered from the log instead
/// of from inference.
private let logger = AppLogger(category: "SessionBadgeStore")

// BEGIN UnreadVisibility
/// [FIX-261028-10] Which unread marks stand. Unread is for chats the user can
/// open from the home list and read; a sub agent's own conversation
/// (sessions.parent_session_id set) is never a row there, so a mark on it
/// could never be cleared and would hold the app-icon badge forever. The same
/// goes for a chat that no longer exists. A sub agent finishing makes its
/// PARENT unread (AIChatViewModel+BackgroundTask), never itself.
enum UnreadVisibility {
    enum Kind: Equatable {
        /// A home-list chat (no parent).
        case visible
        /// A sub agent's conversation.
        case subAgent
        /// No such session (deleted, or never saved).
        case missing
    }

    /// The marks to drop: every sub agent's, and with `dropMissing` every
    /// mark on a session that does not exist. An id not in `kinds` (not
    /// looked up) is kept.
    static func toDrop(_ ids: Set<String>, kinds: [String: Kind], dropMissing: Bool) -> Set<String> {
        ids.filter {
            switch kinds[$0] {
            case .subAgent?: return true
            case .missing?: return dropMissing
            default: return false
            }
        }
    }
}
// END UnreadVisibility

/// A transient, prioritized status that can be shown as a small corner badge on
/// a session's list-cell icon. Ordered, head-of-queue wins.
///
/// The design is a per-session *queue* rather than a single flag so multiple
/// concurrent statuses can coexist (e.g. a session is both background-paused and
/// iCloud-syncing): the highest-priority one is shown, and when it's cleared the
/// next one surfaces. Only `.paused` is produced today; the enum + queue exist so
/// future states (`.iCloudSyncing`, `.error`, `.uploading`, …) drop in without a
/// rearchitecture, and so iOS/Android stay structurally aligned.
///
/// Note: the existing iCloud badge in `SessionRow` is *derived* from
/// `ChatSession.isRemote` and is intentionally left as the render fallback — it
/// is not migrated into this queue. The queue owns the new, transient states.
enum SessionBadgeState: String, Codable {
    /// The session's agent task was suspended by the system while backgrounded
    /// (the "Interrupted — tap Resume" condition). Cleared once the user opens
    /// the session. Rendered as an orange circle with a white exclamation mark.
    case paused

    /// Reserved for future use — an explicit iCloud-syncing state, should we ever
    /// move the derived `isRemote` badge into the queue. Not produced yet.
    case iCloudSyncing

    /// [T-ios-session-unread-badge] A background task finished and posted its
    /// completion notification, so this session has an unread new message.
    /// Cleared the moment the user opens the session (loadSession). Rendered as
    /// a small red dot at the icon's TOP-trailing corner — a different corner
    /// from `.paused` (bottom-trailing), so the two can coexist.
    /// [FEAT-261024-04] Persisted since the Unread section: a section that
    /// empties on every relaunch would lose exactly the chats it is for. Its
    /// entry stamp is the chat's `unreadAt` (first time it became unread).
    case unread
}

/// Owns the per-session badge-state queues and their persistence. Observed by
/// `SessionRow` (like `SessionLockStore`) so a change re-evaluates the affected
/// rows in place.
@MainActor
final class SessionBadgeStore: ObservableObject {
    static let shared = SessionBadgeStore()

    /// sessionId → ordered badge states (index 0 = highest priority, shown).
    /// `@Published` so observing rows refresh when a session's queue changes.
    @Published private(set) var badgeStates: [String: [SessionBadgeState]] = [:]

    /// sessionId → state → when the session LAST ENTERED that state. Drives
    /// the group-card passthrough freshness window (stale badges go silent on
    /// the card while the row keeps showing them). Mutated in lockstep with
    /// badgeStates, so the @Published above covers UI refresh; a badge that
    /// crosses the window purely by time elapsing is picked up on the next
    /// ambient list refresh rather than by a dedicated timer.
    private(set) var badgeTimestamps: [String: [SessionBadgeState: Date]] = [:]

    /// [FEAT-261025-01] sessionId -> when it was read, for chats read while
    /// unread whose mirror row stays in the Unread section (read style).
    /// Set when `.unread` is removed, cleared when it comes back (a new
    /// reply, Mark as Unread, Undo of Mark All as Read). [FIX-261030-18] Gone
    /// 15 minutes after the read, on time: every change re-arms the one
    /// expiry timer (`scheduleReadExpiry`) for the earliest read row, and a
    /// return to the foreground or a cold start sweeps the ones that passed
    /// while away (`sweepRead`). Running no longer releases them. Saved, so a
    /// cold start within the retention still shows them.
    @Published private(set) var readTimestamps: [String: Date] = [:] {
        didSet { if readTimestamps != oldValue { scheduleReadExpiry() } }
    }

    /// [FEAT-261025-01] How long a read chat keeps its row. 15 minutes; the
    /// debug server can shorten it for a run (debug.unread.setRetention), it
    /// is not saved. [FIX-261030-18] A change re-arms the expiry timer.
    static var readRetention: TimeInterval = UnreadRetention.defaultSeconds {
        didSet { SessionBadgeStore.shared.scheduleReadExpiry() }
    }

    /// [FIX-261030-18] The expiry timer: one work item for the earliest read
    /// row's `readAt + readRetention`, re-armed on every change. Main actor,
    /// like every change to the unread and read sets, so it never runs in the
    /// middle of one: a reply that turns a row unread either lands first
    /// (the row's read time is gone, nothing to expire) or right after (the
    /// row had already left at its time, and comes back as an unread row).
    private var readExpiryWork: DispatchWorkItem?
    private var readExpiryAt: Date?

    /// [FEAT-261107-09] Recent mode: sessionId -> the chat's last LOCAL
    /// activity (a reply landing, a read of an unread chat, a run starting or
    /// ending, a message written here). Not the session's updatedAt: iCloud
    /// merges, backup restores and the Handoff import move that. Saved on
    /// this device only, never synced or backed up by the app. A read, idle
    /// chat leaves the Recent section `recentWindow` after its last activity,
    /// on the expiry timer or at a return to the foreground / a cold start.
    @Published private(set) var activeTimestamps: [String: Date] = [:] {
        didSet { if activeTimestamps != oldValue { scheduleRecentExpiry() } }
    }

    /// [FEAT-261107-09] Chats whose loop is running now
    /// (`SessionActivityTracker.activeSessions`). A running chat is in the
    /// Recent section in the normal colour and never expires. Not saved:
    /// nothing runs after a relaunch.
    @Published private(set) var runningIds: Set<String> = [] {
        didSet { if runningIds != oldValue { scheduleRecentExpiry() } }
    }

    /// [FEAT-261107-09] How long a read, idle chat stays in the Recent
    /// section. The debug server can shorten it for a run, it is not saved.
    static var recentWindow: TimeInterval = RecentRetention.windowSeconds {
        didSet { SessionBadgeStore.shared.scheduleRecentExpiry() }
    }

    /// [FEAT-261107-09] Activity is recorded in Recent mode only, so the
    /// Unread mode behaves exactly as before the switch.
    static var recordsActivity: Bool { UnreadPartition.mode == .recent }

    private var recentExpiryWork: DispatchWorkItem?
    private var recentExpiryAt: Date?
    private var runningSink: AnyCancellable?

    private static let storageKey = "sessionBadgeStates.v1"
    private static let timestampsKey = "sessionBadgeTimestamps.v1"
    private static let readAtKey = "sessionUnreadReadAt.v1"
    private static let activeAtKey = "sessionRecentActiveAt.v1"

    /// [FIX-261028-10] Sessions found to be a sub agent's (parent set): an
    /// unread mark on one is refused at once. Learned from the session table
    /// (`purgeHiddenUnread`), and joined by the sub agents running now.
    private var knownSubAgentIds: Set<String> = []

    private init() {
        restore()
        // A cold start is a return to the foreground for the read rows.
        sweepRead(trigger: "coldStart", persistIfChanged: false)
        sweepRecent(trigger: "coldStart", persistIfChanged: false)
        // [FEAT-261107-09] Run starts and ends are activity, from the one
        // place every loop reports to.
        runningSink = SessionActivityTracker.shared.$activeSessions
            .removeDuplicates()
            .sink { [weak self] ids in
                MainActor.assumeIsolated { self?.runningChanged(ids) }
            }
        // [FIX-261028-10] Marks left on sub agents' conversations or on chats
        // gone since (by earlier builds, or a deletion this store missed).
        purgeHiddenUnread(trigger: "coldStart")
    }

    // MARK: - Query

    /// The badge state to render for `sessionId`, or nil if the queue is empty.
    func topBadge(for sessionId: String) -> SessionBadgeState? {
        badgeStates[sessionId]?.first
    }

    /// Whether `sessionId` currently carries the `.unread` hint. Rendered as a
    /// separate top-trailing red dot, independent of `topBadge` (which owns the
    /// bottom-trailing corner), so an unread session can also show e.g. ⏸.
    func hasUnread(for sessionId: String) -> Bool {
        badgeStates[sessionId]?.contains(.unread) ?? false
    }

    /// The highest-priority *corner-badge* state for `sessionId`, skipping
    /// `.unread` (which renders separately as a top-trailing dot, not through the
    /// bottom-trailing corner badge). `.unread` is pushed to the queue front, so
    /// `topBadge` alone would shadow a coexisting `.paused`; this returns the
    /// first non-`.unread` entry instead.
    func topCornerBadge(for sessionId: String) -> SessionBadgeState? {
        badgeStates[sessionId]?.first { $0 != .unread }
    }

    /// Whether the session carries any corner-badge state (paused / error /
    /// any future non-unread kind) entered within `window` of now. This is
    /// the GROUP-CARD passthrough filter only — rows render topCornerBadge
    /// unfiltered regardless of age. A state with no recorded timestamp
    /// (legacy persisted queues predate stamping) counts as stale: silencing
    /// unknown-age leftovers is the point of the window.
    func hasRecentCornerBadge(for sessionId: String, within window: TimeInterval) -> Bool {
        guard let queue = badgeStates[sessionId] else { return false }
        let cutoff = Date().addingTimeInterval(-window)
        return queue.contains { state in
            guard state != .unread else { return false }
            guard let stamped = badgeTimestamps[sessionId]?[state] else { return false }
            return stamped >= cutoff
        }
    }

    /// All session ids currently carrying `.unread`. Aggregation-pass form of
    /// `hasUnread(for:)`: the sidebar grouping calls this ONCE and does hash
    /// lookups per member, instead of entering the store once per member.
    /// O(badged sessions) to build — a small set, unrelated to list size.
    var unreadSessionIds: Set<String> {
        Self.unreadIds(in: badgeStates)
    }

    /// The unread sessions of a `badgeStates` snapshot - for a publisher's
    /// value. [FIX-261027-33] The app-icon / Dock badge counts these.
    nonisolated static func unreadIds(in states: [String: [SessionBadgeState]]) -> Set<String> {
        var out: Set<String> = []
        for (sid, queue) in states where queue.contains(.unread) {
            out.insert(sid)
        }
        return out
    }

    /// [FEAT-261024-04] Unread chats with the time each first became unread.
    /// A queue entry with no stamp (none is written that way) sorts last.
    var unreadTimestamps: [String: Date] {
        var out: [String: Date] = [:]
        for (sid, queue) in badgeStates where queue.contains(.unread) {
            out[sid] = badgeTimestamps[sid]?[.unread] ?? .distantPast
        }
        return out
    }

    /// All session ids passing `hasRecentCornerBadge(for:within:)`, with the
    /// cutoff computed ONCE for the whole pass (the per-member form allocates
    /// a Date per call). Same aggregation-pass rationale as above. The result
    /// also serves as a memo-key component: as badges age past the window the
    /// set built on the next evaluation differs, which is exactly the
    /// "picked up on the next ambient refresh" semantics the per-member
    /// query already had.
    func freshCornerBadgeSessionIds(within window: TimeInterval) -> Set<String> {
        let cutoff = Date().addingTimeInterval(-window)
        var out: Set<String> = []
        for (sid, queue) in badgeStates {
            guard let stamps = badgeTimestamps[sid] else { continue }
            let fresh = queue.contains { state in
                guard state != .unread else { return false }
                guard let stamped = stamps[state] else { return false }
                return stamped >= cutoff
            }
            if fresh { out.insert(sid) }
        }
        return out
    }

    #if DEBUG
    /// Test injection: set a badge with a back-dated entry stamp so the
    /// freshness window is exercisable from the debug server.
    func debugSetBadge(_ state: SessionBadgeState, for sessionId: String, enteredAt: Date) {
        pushFront(state, for: sessionId, source: .debugInject)
        badgeTimestamps[sessionId, default: [:]][state] = enteredAt
        logger.info(
            "[BadgeStamp] debug-inject sid=\(sessionId.prefix(8)) state=\(state.rawValue) " +
            "enteredAt=\(Self.stampDesc(enteredAt)) age=\(Self.ageDesc(enteredAt))")
        persist()
    }
    #endif

    // MARK: - Mutation

    /// Push `state` to the *front* of the session's queue (highest priority).
    /// No-op if the same state is already at the front, so repeated interruptions
    /// don't stack duplicates. Persists.
    ///
    /// [T-ios-group-pause-badge-restamp] `restamp` distinguishes the two ways a
    /// state gets pushed, which the caller knows and this store cannot infer:
    ///
    ///   • `true` (default) — a REAL new entry into the state (an actual
    ///     interruption just happened). The freshness window keys off the last
    ///     genuine entry, so this overwrites any existing stamp.
    ///   • `false` — the state was merely RE-DETECTED for a session that was
    ///     already in it (loading an old chat whose DB tail still looks
    ///     interrupted, a background pre-warm, a cached VM re-deriving its
    ///     flags). This is the same situation `reconcileInterruptedSessions`
    ///     handles after a hard kill, and it takes the same line: keep the
    ///     existing stamp, and only stamp now when none survives.
    ///
    /// Why it matters: the group-card badge only passes states entered within
    /// the last 24h. When every push re-stamped unconditionally, simply opening
    /// (or cold-start scanning) a chat interrupted days ago reset its stamp to
    /// now, so a long-stale pause flagged its whole group forever — the more
    /// often the user looked at it, the less able it was to expire.
    func pushFront(
        _ state: SessionBadgeState,
        for sessionId: String,
        restamp: Bool = true,
        source: StampSource = .push
    ) {
        // [FIX-261028-10] Every unread mark comes through here (a finished
        // turn, Mark as Unread, Undo, the debug server). A sub agent's
        // conversation is never one; one not known yet is looked up below.
        if state == .unread, isKnownSubAgent(sessionId) {
            logger.info("[Unread] refused sid=\(sessionId.prefix(8)) source=\(source.rawValue): sub agent session")
            return
        }
        var queue = badgeStates[sessionId] ?? []
        // [FEAT-261024-04] Another turn finishing in a chat that is already
        // unread keeps its first unread time, so the Unread section does not
        // reshuffle while background work keeps completing.
        let restamp = state == .unread ? (restamp && !queue.contains(.unread)) : restamp
        // Drop any existing copy so the state isn't duplicated, then prepend.
        queue.removeAll { $0 == state }
        queue.insert(state, at: 0)
        badgeStates[sessionId] = queue
        // [FEAT-261025-01] Unread again: a kept read row is an unread row
        // again (it goes back up with its new unreadAt).
        if state == .unread { readTimestamps.removeValue(forKey: sessionId) }
        // [FEAT-261107-09] A reply landing (or Mark as Unread) is activity.
        if state == .unread { noteActivity(sessionId, source: "unread", persistNow: false) }
        let previous = badgeTimestamps[sessionId]?[state]
        let wrote = restamp || previous == nil
        if wrote {
            let now = Date()
            badgeTimestamps[sessionId, default: [:]][state] = now
            // [T-ios-badge-diag] The line to grep when a stamp moved and nobody
            // knows who moved it. `restamp` is the caller's declared intent;
            // `age` is how old the stamp being overwritten was, which is what
            // makes an unwanted refresh obvious at a glance (overwriting a
            // 3-day-old stamp is almost always the bug, not the intent).
            logger.info(
                "[BadgeStamp] write sid=\(sessionId.prefix(8)) state=\(state.rawValue) " +
                "source=\(source.rawValue) restamp=\(restamp) " +
                "old=\(Self.stampDesc(previous)) new=\(Self.stampDesc(now)) " +
                "overwroteAge=\(Self.ageDesc(previous))")
        } else {
            logger.info(
                "[BadgeStamp] keep sid=\(sessionId.prefix(8)) state=\(state.rawValue) " +
                "source=\(source.rawValue) restamp=false kept=\(Self.stampDesc(previous)) " +
                "age=\(Self.ageDesc(previous))")
        }
        persist()
        // [FIX-261028-10] Not a known sub agent yet: check the session table.
        // A missing row is left alone here (it may still be being written).
        if state == .unread { purgeHiddenUnread(trigger: "write", ids: [sessionId], dropMissing: false) }
    }

    // MARK: - Hidden sessions (FIX-261028-10)

    /// A sub agent's conversation, as far as is known without a lookup.
    func isKnownSubAgent(_ sessionId: String) -> Bool {
        knownSubAgentIds.contains(sessionId)
            || SessionActivityTracker.shared.subAgentSessions.contains(sessionId)
    }

    /// Remember these as sub agents' conversations and drop their marks.
    func noteSubAgentSessions(_ ids: Set<String>) {
        let new = ids.subtracting(knownSubAgentIds)
        guard !new.isEmpty else { return }
        knownSubAgentIds.formUnion(new)
        dropHidden(new, missing: [], trigger: "noted")
    }

    /// Looks the marked sessions up (all unread and kept read ones, or just
    /// `ids`) and drops the marks of sub agents' conversations and, with
    /// `dropMissing`, of sessions that no longer exist. At a cold start, at a
    /// return to the foreground, and after every new unread mark.
    @discardableResult
    func purgeHiddenUnread(trigger: String, ids: Set<String>? = nil, dropMissing: Bool = true) -> Task<Set<String>, Never> {
        let candidates = ids ?? unreadSessionIds.union(readTimestamps.keys).union(activeTimestamps.keys)
        return Task { @MainActor in
            guard !candidates.isEmpty else { return [] }
            var kinds: [String: UnreadVisibility.Kind] = [:]
            for sid in candidates {
                if let s = await ChatStore.shared.getSession(sid) {
                    kinds[sid] = s.isChild ? .subAgent : .visible
                } else {
                    kinds[sid] = .missing
                }
            }
            // A row not found only counts as gone when the table answers at
            // all: before the first unlock (protected data) or with the
            // database not open, every lookup misses, and that must not wipe
            // every unread mark.
            var dropMissing = dropMissing
            if dropMissing, kinds.values.contains(.missing),
               await ChatStore.shared.listSessions(limit: 1).isEmpty {
                logger.info("[Unread] purge trigger=\(trigger): session table empty or unreadable, missing marks kept")
                dropMissing = false
            }
            let drop = UnreadVisibility.toDrop(candidates, kinds: kinds, dropMissing: dropMissing)
            let subAgents = Set(kinds.filter { $0.value == .subAgent }.keys)
            knownSubAgentIds.formUnion(subAgents)
            dropHidden(drop.intersection(subAgents), missing: drop.subtracting(subAgents), trigger: trigger)
            return drop
        }
    }

    /// Drop the unread mark and the kept read row (not the read stamp
    /// `remove(.unread)` would write) of sub agents' conversations; a missing
    /// session loses its whole queue, like a deleted one.
    private func dropHidden(_ subAgents: Set<String>, missing: Set<String>, trigger: String) {
        var dropped: [String] = []
        for sid in subAgents where badgeStates[sid]?.contains(.unread) == true || readTimestamps[sid] != nil
            || activeTimestamps[sid] != nil {
            var queue = badgeStates[sid] ?? []
            queue.removeAll { $0 == .unread }
            if queue.isEmpty { badgeStates.removeValue(forKey: sid) } else { badgeStates[sid] = queue }
            badgeTimestamps[sid]?.removeValue(forKey: .unread)
            if badgeTimestamps[sid]?.isEmpty == true { badgeTimestamps.removeValue(forKey: sid) }
            activeTimestamps.removeValue(forKey: sid)
            readTimestamps.removeValue(forKey: sid)
            dropped.append(sid)
        }
        for sid in missing where badgeStates[sid] != nil || readTimestamps[sid] != nil || activeTimestamps[sid] != nil {
            badgeStates.removeValue(forKey: sid)
            badgeTimestamps.removeValue(forKey: sid)
            readTimestamps.removeValue(forKey: sid)
            activeTimestamps.removeValue(forKey: sid)
            dropped.append(sid)
        }
        guard !dropped.isEmpty else { return }
        logger.info("[Unread] purge trigger=\(trigger) subAgent=\(subAgents.count) missing=\(missing.count) " +
                    "dropped=[\(dropped.map { $0.prefix(8) }.joined(separator: ","))]")
        persist()
    }

    /// [T-ios-badge-diag] Who asked for a stamp write. Carried into the log so a
    /// stray refresh can be attributed to a call site without re-reading code.
    enum StampSource: String {
        /// A live interruption observed by the owning chat VM.
        case push
        /// The load/pre-warm path re-deriving an interruption that already happened.
        case redetect
        /// Launch/foreground reconcile restoring a marker from the DB tail.
        case reconcile
        /// The one-time repair of stamps polluted by earlier builds.
        case repair
        /// DEBUG injection from the debug RPC.
        case debugInject
    }

    /// Compact, greppable timestamp rendering (`nil` stays visible as "none").
    private static func stampDesc(_ date: Date?) -> String {
        guard let date else { return "none" }
        return String(format: "%.0f", date.timeIntervalSince1970)
    }

    /// How long ago a stamp was, in hours — the number that actually matters
    /// against the 24h window.
    private static func ageDesc(_ date: Date?) -> String {
        guard let date else { return "n/a" }
        return String(format: "%.1fh", -date.timeIntervalSinceNow / 3600)
    }

    /// Remove `state` from the session's queue (if present). The next state in
    /// the queue, if any, becomes the visible badge. Persists.
    func remove(_ state: SessionBadgeState, for sessionId: String) {
        guard var queue = badgeStates[sessionId] else { return }
        let before = queue.count
        queue.removeAll { $0 == state }
        guard queue.count != before else { return }
        if queue.isEmpty {
            badgeStates.removeValue(forKey: sessionId)
        } else {
            badgeStates[sessionId] = queue
        }
        let dropped = badgeTimestamps[sessionId]?[state]
        badgeTimestamps[sessionId]?.removeValue(forKey: state)
        // [FEAT-261025-01] Read now: the mirror row stays, in the read style,
        // until a return to the foreground finds this older than the
        // retention. Only an unread chat gets here (the guard above), so
        // opening a kept chat again does not extend its stay.
        if state == .unread { readTimestamps[sessionId] = Date() }
        // [FEAT-261107-09] Reading an unread chat is activity; the guard
        // above makes reading it again a no-op, so that never renews.
        if state == .unread { noteActivity(sessionId, source: "read", persistNow: false) }
        if badgeTimestamps[sessionId]?.isEmpty == true {
            badgeTimestamps.removeValue(forKey: sessionId)
        }
        // [FEAT-261024-04] Every way of reading a chat ends here (opening it
        // from either of its rows, a pushed chat appearing, loadSession, Mark
        // as Read). [FEAT-261024-06] Both its rows read this one state, so
        // both dots go at once; [FEAT-261025-01] its mirror row stays, read.
        // [T-ios-badge-diag] Dropping the stamp is what lets a later re-add mint
        // a brand-new one — the recurrence mechanism behind the original bug.
        // Logged so a remove→re-add churn loop is visible as a pattern rather
        // than having to be deduced.
        logger.info(
            "[BadgeStamp] drop sid=\(sessionId.prefix(8)) state=\(state.rawValue) " +
            "droppedStamp=\(Self.stampDesc(dropped)) age=\(Self.ageDesc(dropped))")
        persist()
    }

    /// [T-ios-session-paused-badge-hardkill] Reconcile the `.paused` badges
    /// against the authoritative set of currently-interrupted sessions (derived
    /// from the persisted message tail by `ChatStore.interruptedSessionIds`).
    /// Called once at launch so a session hard-killed (jetsam/SIGKILL) while
    /// running — which never hit the background-expiry push path — still shows
    /// the badge after restart, and a session that is NO longer interrupted
    /// (resumed/completed before the kill) gets its stale badge cleared.
    ///
    /// Only touches `.paused`; other queued states are left intact.
    func reconcileInterruptedSessions(
        _ interruptedIds: Set<String>,
        entryDates: [String: Date] = [:],
        trigger: String = "unspecified"
    ) {
        var changed = false
        // [T-ios-badge-diag] Per-run tallies. The single most useful signal here
        // is `fallbackNow`: every one of those is a badge whose age is a guess,
        // and a large count means the tail dates aren't arriving — the exact
        // condition that made 288 stale pauses look current on the reporter's
        // device. `firstStamp` vs `keptStamp` shows whether reconcile is
        // restoring markers (expected) or re-minting them (not).
        var firstStamp = 0, keptStamp = 0, fromTailDate = 0, fallbackNow = 0, cleared = 0
        // Add .paused for interrupted sessions that don't have it yet.
        for sid in interruptedIds where badgeStates[sid]?.contains(.paused) != true {
            var queue = badgeStates[sid] ?? []
            queue.insert(.paused, at: 0)
            badgeStates[sid] = queue
            // Reconcile RESTORES a marker after a hard kill; it is not a new
            // entry into the state, so keep an existing stamp. Only stamp now
            // when none survives (the original push never happened/persisted).
            //
            // [T-ios-group-pause-badge-reconcile-stamp] When none survives, use
            // the DB tail's own timestamp — the moment the session was actually
            // left hanging — NOT `Date()`. This is the path that kept the 24h
            // window broken even after the pushFront fix: reconcile runs on
            // every launch AND every foreground, and a device carrying hundreds
            // of long-interrupted sessions (288 on the reporter's, per
            // [ChatStore.interruptedSessionIds] in their log) had every one of
            // them stamped "now" the first time the window shipped. It also
            // recurs: `remove` drops the stamp, so any later re-add would mint
            // a fresh one again. Falling back to `Date()` only when the tail
            // date is genuinely unavailable keeps the old behavior for the
            // case it was written for.
            if badgeTimestamps[sid]?[.paused] == nil {
                let tailDate = entryDates[sid]
                let stamp = tailDate ?? Date()
                badgeTimestamps[sid, default: [:]][.paused] = stamp
                firstStamp += 1
                if tailDate != nil { fromTailDate += 1 } else { fallbackNow += 1 }
                // Per-session detail only for the fallback case: those are the
                // ones whose age is unverified, so they're worth naming. The
                // tail-dated majority is covered by the summary counts, keeping
                // a 288-session reconcile from emitting 288 lines.
                if tailDate == nil {
                    logger.info(
                        "[BadgeStamp] reconcile-fallback sid=\(sid.prefix(8)) — no tail date, " +
                        "stamped now (age unverified)")
                }
            } else {
                keptStamp += 1
            }
            changed = true
        }
        // Remove .paused from sessions that are no longer interrupted.
        for (sid, queue) in badgeStates where queue.contains(.paused) && !interruptedIds.contains(sid) {
            var q = queue
            q.removeAll { $0 == .paused }
            if q.isEmpty { badgeStates.removeValue(forKey: sid) } else { badgeStates[sid] = q }
            badgeTimestamps[sid]?.removeValue(forKey: .paused)
            changed = true
            cleared += 1
        }
        if changed { persist() }
        logger.info(
            "[BadgeReconcile] trigger=\(trigger) interrupted=\(interruptedIds.count) " +
            "tailDatesAvailable=\(entryDates.count) firstStamp=\(firstStamp) " +
            "keptStamp=\(keptStamp) fromTailDate=\(fromTailDate) fallbackNow=\(fallbackNow) " +
            "clearedNoLongerInterrupted=\(cleared) changed=\(changed)")
    }

    /// [T-ios-group-pause-badge-reconcile-stamp] Correct `.paused` stamps that
    /// earlier builds wrote as "now" for sessions that had actually been
    /// interrupted long before.
    ///
    /// Why a repair is needed at all: the stamp is persisted, so fixing the
    /// writers only stops NEW pollution — every install that already ran a
    /// build between the window shipping (2026-08-02) and this fix still holds
    /// stamps saying a days-old pause happened moments ago, and the group card
    /// reads those. The reporter's device had 288 interrupted sessions, so this
    /// is the bulk of them.
    ///
    /// Strategy — trust the DB, never guess: a stamp is rewritten ONLY when the
    /// session's interrupted tail is demonstrably older than the stamp claims.
    /// The tail date is the real entry time, so "stamp newer than tail" can only
    /// mean the stamp was minted by a re-detect/reconcile rather than by the
    /// interruption itself. A tolerance absorbs the ordinary case where the push
    /// legitimately lands a moment after the message is written.
    ///
    /// Deliberately NOT "wipe everything unknown": that would silence genuinely
    /// fresh badges too (a real interruption 10 minutes ago), trading a
    /// false-positive for a false-negative. Sessions absent from `entryDates`
    /// (no longer interrupted) are left alone — reconcile's removal pass owns
    /// those. Runs once per launch and is idempotent: after the first pass the
    /// stamps already match the tails, so nothing changes on later passes.
    func repairPollutedPausedStamps(entryDates: [String: Date]) {
        /// A push racing its own message write can land slightly after it.
        /// Anything beyond this gap is a re-stamp, not the original entry.
        let tolerance: TimeInterval = 5 * 60
        var repaired = 0
        var examined = 0
        var maxShiftHours: Double = 0
        for (sid, tailDate) in entryDates {
            guard let stamped = badgeTimestamps[sid]?[.paused] else { continue }
            examined += 1
            guard stamped > tailDate.addingTimeInterval(tolerance) else { continue }
            let shiftHours = stamped.timeIntervalSince(tailDate) / 3600
            maxShiftHours = max(maxShiftHours, shiftHours)
            // [T-ios-badge-diag] Per-session detail: which stamp was wrong and
            // by how much. `shift` is the size of the lie — a stamp claiming a
            // pause was 0h old when the tail says 72h shows up as shift=72.0h.
            logger.info(
                "[BadgeRepair] fix sid=\(sid.prefix(8)) " +
                "wasStamped=\(Self.stampDesc(stamped)) (age \(Self.ageDesc(stamped))) → " +
                "tail=\(Self.stampDesc(tailDate)) (age \(Self.ageDesc(tailDate))) " +
                "shift=\(String(format: "%.1f", shiftHours))h")
            badgeTimestamps[sid, default: [:]][.paused] = tailDate
            repaired += 1
        }
        if repaired > 0 { persist() }
        // Always emit the summary, including the repaired=0 steady state: that
        // zero IS the signal that the self-heal has converged. A count that
        // stays high across launches means something is still re-polluting the
        // stamps and this is only papering over it — the thing to notice early.
        logger.info(
            "[BadgeRepair] summary examined=\(examined) repaired=\(repaired) " +
            "maxShift=\(String(format: "%.1f", maxShiftHours))h " +
            "tailDatesAvailable=\(entryDates.count)")
    }

    /// Remove a session's entire queue (e.g. when the session is deleted).
    func clearAll(for sessionId: String) {
        readTimestamps.removeValue(forKey: sessionId)
        activeTimestamps.removeValue(forKey: sessionId)
        guard badgeStates[sessionId] != nil else { persist(); return }
        badgeStates.removeValue(forKey: sessionId)
        badgeTimestamps.removeValue(forKey: sessionId)
        persist()
    }

    // MARK: - Unread section (FEAT-261024-04)

    /// Mark as Read from a row's menu: the same path as opening the chat.
    func markRead(_ sessionId: String) {
        remove(.unread, for: sessionId)
    }

    /// Mark as Unread from a row's menu: unread from now, so it goes to the
    /// top of the section.
    func markUnread(_ sessionId: String) {
        guard !hasUnread(for: sessionId) else { return }
        pushFront(.unread, for: sessionId)
    }

    /// Mark All as Read. Returns what they were, for Undo.
    @discardableResult
    func markAllRead() -> [String: Date] {
        let snapshot = unreadTimestamps
        for sid in snapshot.keys { remove(.unread, for: sid) }
        logger.info("[Unread] mark-all-read count=\(snapshot.count)")
        return snapshot
    }

    /// [FEAT-261025-01] A return to the foreground (background -> active) or
    /// a cold start: read rows whose 15 minutes passed while away leave at
    /// once. [FIX-261030-18] In the foreground the expiry timer does the same
    /// on time (`expireRead`); an unread chat is never swept.
    func sweepRead(trigger: String, now: Date = Date(), persistIfChanged: Bool = true) {
        guard !readTimestamps.isEmpty else { return }
        let kept = UnreadRetention.sweep(readAt: readTimestamps.mapValues(\.timeIntervalSince1970),
                                         unread: unreadSessionIds,
                                         now: now.timeIntervalSince1970, retention: Self.readRetention)
        let gone = readTimestamps.count - kept.count
        logger.info("[Unread] sweep-read trigger=\(trigger) kept=\(kept.count) gone=\(gone) " +
                    "retention=\(Int(Self.readRetention))s")
        guard gone > 0 else { return }
        readTimestamps = readTimestamps.filter { kept[$0.key] != nil }
        if persistIfChanged { persist() }
    }

    /// [FIX-261030-18] Arms the expiry timer for the earliest read row that
    /// is not unread again (`UnreadRetention.nextExpiry`), or cancels it when
    /// there is none. Re-arming for the same moment keeps the armed one.
    func scheduleReadExpiry() {
        let next = UnreadRetention.nextExpiry(readAt: readTimestamps.mapValues(\.timeIntervalSince1970),
                                              unread: unreadSessionIds, retention: Self.readRetention)
            .map { Date(timeIntervalSince1970: $0) }
        guard next != readExpiryAt || readExpiryWork == nil || next == nil else { return }
        readExpiryWork?.cancel()
        readExpiryWork = nil
        readExpiryAt = next
        guard let next else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.expireRead(trigger: "timer") }
        }
        readExpiryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, next.timeIntervalSinceNow), execute: work)
        logger.info("[Unread] read-expiry armed in \(Int(max(0, next.timeIntervalSinceNow)))s rows=\(readTimestamps.count)")
    }

    /// [FIX-261030-18] The expiry timer fired: read rows whose time is up
    /// leave, judged against the unread set as it is NOW - a chat that turned
    /// unread meanwhile has no read time any more and stays, as an unread
    /// row. Then the timer is re-armed for the next one.
    func expireRead(trigger: String, now: Date = Date()) {
        readExpiryWork = nil
        readExpiryAt = nil
        let gone = UnreadRetention.expired(readAt: readTimestamps.mapValues(\.timeIntervalSince1970),
                                           unread: unreadSessionIds,
                                           now: now.timeIntervalSince1970, retention: Self.readRetention)
        guard !gone.isEmpty else {
            scheduleReadExpiry()
            return
        }
        readTimestamps = readTimestamps.filter { !gone.contains($0.key) }
        logger.info("[Unread] read-expired trigger=\(trigger) ids=[\(gone.map { $0.prefix(8) }.joined(separator: ","))] kept=\(readTimestamps.count)")
        persist()
    }

    /// [FEAT-261028-02] Read rows dropped at once (the section turned off
    /// for too few pinned chats and groups above the date buckets). Their own
    /// rows stay. [FIX-261030-18] Running no longer releases them.
    func releaseRead(_ ids: Set<String>, reason: String) {
        let hit = ids.filter { readTimestamps[$0] != nil }
        guard !hit.isEmpty else { return }
        for sid in hit { readTimestamps.removeValue(forKey: sid) }
        logger.info("[Unread] release-read reason=\(reason) ids=[\(hit.map { $0.prefix(8) }.joined(separator: ","))]")
        persist()
    }

    /// Undo of Mark All as Read: back to unread with the times they had, for
    /// the chats that still exist, are not unread again already and are not
    /// on screen (`excluding`: opened since, or being looked at).
    func restoreUnread(_ snapshot: [String: Date], excluding: Set<String>,
                       exists: (String) -> Bool) {
        var restored = 0
        for (sid, at) in snapshot where !hasUnread(for: sid) && !excluding.contains(sid) && exists(sid) {
            // [FEAT-261107-09] Undo is not activity: the time Mark All as
            // Read wrote stays (shared spec, recent lifecycle L20).
            let keptActive = activeTimestamps[sid]
            pushFront(.unread, for: sid)
            badgeTimestamps[sid, default: [:]][.unread] = at
            activeTimestamps[sid] = keptActive
            restored += 1
        }
        if restored > 0 { persist() }
        logger.info("[Unread] undo mark-all-read restored=\(restored) of \(snapshot.count)")
    }

    // MARK: - Recent section (FEAT-261107-09)

    /// A local change of the chat: activity for the Recent section (shared
    /// spec v2 events unread / read / active / runStart / runEnd). Never
    /// called for sync merges, imports or restores. A message written during
    /// a run is skipped: the run's end stamps the chat once.
    func noteActivity(_ sessionId: String, source: String, at now: Date = Date(), persistNow: Bool = true) {
        guard Self.recordsActivity, !sessionId.isEmpty, !isKnownSubAgent(sessionId) else { return }
        if source == "message", runningIds.contains(sessionId) { return }
        if let old = activeTimestamps[sessionId], old >= now { return }
        activeTimestamps[sessionId] = now
        logger.info("[Recent] activity sid=\(sessionId.prefix(8)) source=\(source)")
        if persistNow { persist() }
    }

    /// The tracker's running set changed: chats that started or stopped are
    /// activity.
    private func runningChanged(_ ids: Set<String>) {
        guard ids != runningIds else { return }
        let started = ids.subtracting(runningIds)
        let ended = runningIds.subtracting(ids)
        runningIds = ids
        guard Self.recordsActivity, !started.isEmpty || !ended.isEmpty else { return }
        for sid in started { noteActivity(sid, source: "runStart", persistNow: false) }
        for sid in ended { noteActivity(sid, source: "runEnd", persistNow: false) }
        persist()
    }

    /// A return to the foreground or a cold start: members whose hour passed
    /// while away leave at once (never an unread or running chat).
    func sweepRecent(trigger: String, now: Date = Date(), persistIfChanged: Bool = true) {
        guard !activeTimestamps.isEmpty else { return }
        let kept = RecentRetention.sweep(activeAt: activeTimestamps.mapValues(\.timeIntervalSince1970),
                                         unread: unreadSessionIds, running: runningIds,
                                         now: now.timeIntervalSince1970, retention: Self.recentWindow)
        let gone = activeTimestamps.count - kept.count
        logger.info("[Recent] sweep trigger=\(trigger) kept=\(kept.count) gone=\(gone) window=\(Int(Self.recentWindow))s")
        guard gone > 0 else { return }
        activeTimestamps = activeTimestamps.filter { kept[$0.key] != nil }
        if persistIfChanged { persist() }
    }

    /// Arms the expiry timer for the earliest member that is neither unread
    /// nor running, or cancels it. Re-arming for the same moment keeps it.
    func scheduleRecentExpiry() {
        let next = RecentRetention.nextExpiry(activeAt: activeTimestamps.mapValues(\.timeIntervalSince1970),
                                              unread: unreadSessionIds, running: runningIds,
                                              retention: Self.recentWindow)
            .map { Date(timeIntervalSince1970: $0) }
        guard next != recentExpiryAt || recentExpiryWork == nil || next == nil else { return }
        recentExpiryWork?.cancel()
        recentExpiryWork = nil
        recentExpiryAt = next
        guard let next else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.expireRecent(trigger: "timer") }
        }
        recentExpiryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, next.timeIntervalSinceNow), execute: work)
    }

    /// The expiry timer fired: members whose hour is up leave, judged
    /// against the unread and running sets as they are now.
    func expireRecent(trigger: String, now: Date = Date()) {
        recentExpiryWork = nil
        recentExpiryAt = nil
        let gone = RecentRetention.expired(activeAt: activeTimestamps.mapValues(\.timeIntervalSince1970),
                                           unread: unreadSessionIds, running: runningIds,
                                           now: now.timeIntervalSince1970, retention: Self.recentWindow)
        guard !gone.isEmpty else {
            scheduleRecentExpiry()
            return
        }
        activeTimestamps = activeTimestamps.filter { !gone.contains($0.key) }
        logger.info("[Recent] expired trigger=\(trigger) ids=[\(gone.map { $0.prefix(8) }.joined(separator: ","))] kept=\(activeTimestamps.count)")
        persist()
    }

    // MARK: - Persistence

    private func persist() {
        // Encode [String: [String]] (rawValues) so a future enum-case addition
        // can't fail to decode the whole store — unknown cases are skipped on
        // restore instead.
        // [FEAT-261024-04] `.unread` is saved too (it used to be stripped so
        // it would not survive relaunch). A build from before still decodes
        // it: the case existed there, it was only never written.
        let raw = badgeStates
            .mapValues { $0.map(\.rawValue) }
            .filter { !$0.value.isEmpty }
        if let data = try? JSONEncoder().encode(raw) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
        // Entry stamps ride a parallel key.
        let rawTs = badgeTimestamps
            .mapValues { perState -> [String: Double] in
                var out: [String: Double] = [:]
                for (state, date) in perState {
                    out[state.rawValue] = date.timeIntervalSince1970
                }
                return out
            }
            .filter { !$0.value.isEmpty }
        if let data = try? JSONEncoder().encode(rawTs) {
            UserDefaults.standard.set(data, forKey: Self.timestampsKey)
        }
        if let data = try? JSONEncoder().encode(readTimestamps.mapValues(\.timeIntervalSince1970)) {
            UserDefaults.standard.set(data, forKey: Self.readAtKey)
        }
        if let data = try? JSONEncoder().encode(activeTimestamps.mapValues(\.timeIntervalSince1970)) {
            UserDefaults.standard.set(data, forKey: Self.activeAtKey)
        }
    }

    private func restore() {
        if let data = UserDefaults.standard.data(forKey: Self.readAtKey),
           let raw = try? JSONDecoder().decode([String: Double].self, from: data) {
            readTimestamps = raw.mapValues { Date(timeIntervalSince1970: $0) }
        }
        if let data = UserDefaults.standard.data(forKey: Self.activeAtKey),
           let raw = try? JSONDecoder().decode([String: Double].self, from: data) {
            activeTimestamps = raw.mapValues { Date(timeIntervalSince1970: $0) }
        }
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey),
              let raw = try? JSONDecoder().decode([String: [String]].self, from: data)
        else { return }
        var restored: [String: [SessionBadgeState]] = [:]
        for (sessionId, rawStates) in raw {
            // Skip unknown/legacy raw values rather than dropping the session.
            let states = rawStates.compactMap { SessionBadgeState(rawValue: $0) }
            if !states.isEmpty { restored[sessionId] = states }
        }
        badgeStates = restored

        if let tsData = UserDefaults.standard.data(forKey: Self.timestampsKey),
           let rawTs = try? JSONDecoder().decode([String: [String: Double]].self, from: tsData) {
            var ts: [String: [SessionBadgeState: Date]] = [:]
            for (sessionId, perState) in rawTs {
                for (rawState, epoch) in perState {
                    guard let state = SessionBadgeState(rawValue: rawState) else { continue }
                    ts[sessionId, default: [:]][state] = Date(timeIntervalSince1970: epoch)
                }
            }
            badgeTimestamps = ts
        }
    }
}

/// [FEAT-261026-20] Sessions with a user_ask card still waiting for an answer:
/// pending and not past its deadline. Drawn on the row's corner and on a
/// folded group's header with the card's own glyph.
///
/// Not a `SessionBadgeState`: the badge queue is persisted, pushed by events,
/// cleared when the chat is opened and filtered to the last 24 h for groups,
/// while this lasts exactly as long as the card does (opening the chat does
/// not answer it; a card with no timeout may wait for days). It is derived
/// live from `UserAskCenter.asks`, whose every resolution (answered, timed
/// out by its 1 s tick, dismissed, superseded by a new message) publishes.
/// The set is published only when it changes, so the many `asks` writes of a
/// card being answered (each keystroke restarts its countdown) do not
/// re-evaluate every row.
@MainActor
final class UserAskPendingIndex: ObservableObject {
    static let shared = UserAskPendingIndex()

    @Published private(set) var sessionIds: Set<String> = []
    private var subscription: AnyCancellable?

    private init() {
        subscription = UserAskCenter.shared.$asks.sink { [weak self] asks in
            let now = Date()
            let ids = Set(asks.values.lazy
                .filter { $0.state == .pending && !$0.isExpired(at: now) }
                .map(\.sessionId))
            guard let self, ids != self.sessionIds else { return }
            self.sessionIds = ids
        }
    }

    /// The card's glyph (UserAskCardView header), shared by row and group.
    static let glyph = "questionmark.bubble.fill"
}
