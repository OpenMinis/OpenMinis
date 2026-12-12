//
//  UnreadPartition.swift
//  Minis - home screen (session list, navigation, settings entry)
//
//  [FEAT-261024-04] The Unread section's pure functions: which chats the
//  section at the top of the home list mirrors (`UnreadPartition.partition`,
//  [FEAT-261024-06] a copy, not a move) and what changed between two layouts
//  of the list (`UnreadListDiff.diff`). No SwiftUI, no stores: the shared cases in
//  src/shared/session-list/ run against the block below as it ships.
//
//  Design: reports/shared/*_PAR-261023-01_unread-section-design (sections 2,
//  3 and 10.4). Map of the ContentView files: ContentView/ContentView.swift.
//

import Foundation

// Kept free of app types so MinisTests/Standalone/UnreadPartitionTests.swift
// can compile it as is.
// BEGIN UnreadPartition
/// Which chats the Unread section mirrors at the top of the list.
///
/// [FEAT-261024-06] A MIRROR, not a move: an unread chat stays where it is
/// (Pinned, its group, its date bucket), with its red dot, and also gets a
/// row in the section. Both rows show the same chat and read the same unread
/// state, so reading it from either one clears both dots, and the mirror row
/// then leaves the section. Nothing ever moves back.
///
/// [FEAT-261025-01] Leaving is not immediate: a chat read in the section
/// keeps its mirror row there, in the read style (no dot, dimmed, still
/// opens the chat), below the unread rows. [FIX-261030-18] It goes 30 minutes
/// after it was read, on time; see UnreadRetention.
///
/// Two rows for one chat need two identities (ForEach and the List's data
/// source want unique ids across the whole list): the mirror row's id is
/// `rowId(for:)`, "unread:<sessionId>". Everything a row does (open, menu,
/// selection, drag) maps it back with `sessionId(ofRow:)`.
enum UnreadPartition {
    /// [FEAT-261107-09] Which rules the section at the top of the home list
    /// follows. `.unread` (v1): unread chats, plus read ones kept 30 minutes
    /// (`partition`, `UnreadRetention`). `.recent` (v2, temporary): unread,
    /// running and locally active within the last hour (`partitionRecent`,
    /// `RecentRetention`). Both code paths and both shared suites stay; this
    /// is the one switch to go back.
    enum Mode: Equatable { case unread, recent }
    static let mode: Mode = .recent

    struct Session: Equatable {
        var id: String
        var updatedAt: Double
        var isPinned: Bool = false
        var folderId: String? = nil
        var isChild: Bool = false
    }

    struct Folder: Equatable {
        var id: String
        var name: String
    }

    /// Where the chat lives in the list, shown as the mirror row's label. A
    /// group outranks a pin, as in the list itself.
    enum Source: Equatable {
        case none
        case pinned
        case folder(id: String, name: String)
    }

    struct Row: Equatable {
        /// The chat's session id.
        var id: String
        var source: Source
        /// [FEAT-261025-01] Read, kept in the section until 30 minutes after
        /// it was read: drawn in the read style.
        var isRead: Bool = false
        /// [FEAT-261107-09] Recent mode: the chat is running now. Drawn in the
        /// normal colour even when it has been read.
        var isRunning: Bool = false
        /// The mirror row's own identity in the list.
        var rowId: String { UnreadPartition.rowId(for: id) }
    }

    struct Section: Equatable {
        /// Mirror rows on screen, in order. Empty while the section is folded.
        var rows: [Row]
        /// Unread rows behind "Show N More". Read rows are never hidden.
        var hiddenCount: Int
        /// The header's count: every unread chat the section mirrors.
        var totalUnread: Int
        /// [FEAT-261025-01] Read rows kept in the section (at most `maxRead`).
        var readCount: Int = 0
        var collapsed: Bool
    }

    struct Output: Equatable {
        /// nil: no section (nothing unread or kept, the setting is off, a
        /// search or select mode is showing, or [FEAT-261028-02] too few
        /// pinned chats and groups above the date buckets).
        var section: Section?
        /// Every chat the section mirrors, hidden rows included. Informational:
        /// the rest of the list is laid out without looking at it.
        var mirroredIds: Set<String>
    }

    static let rowPrefix = "unread:"

    /// [FEAT-261025-01] Read rows kept at once. They do not count against
    /// the section size (that is unread rows only), so this caps them.
    static let maxRead = 10

    /// [FEAT-261028-02] The section shows only when more than this many
    /// rows sit above the date buckets: pinned chats plus group cards. With
    /// fewer, an unread chat is near the top anyway and its red dot is enough.
    static let enableAbove = 4

    /// [FEAT-261028-02] Rows above the date buckets: each pinned chat that is
    /// not in a group (a filed chat shows inside its group, pinned or not),
    /// plus one per group card, folded or open, however many members.
    static func aboveFoldCount(sessions: [Session], folders: [Folder]) -> Int {
        let known = Set(folders.map(\.id))
        let pinned = sessions.filter { s in
            !s.isChild && s.isPinned && !(s.folderId.map(known.contains) ?? false)
        }.count
        return pinned + known.count
    }

    /// [FEAT-261028-02] nil: the caller does not apply the rule, the
    /// section shows as before (the shared cases that leave the count out;
    /// every app sidebar passes one, the macOS one since DOC-261108-02).
    static func aboveFoldAllows(_ aboveFoldCount: Int?) -> Bool {
        aboveFoldCount.map { $0 > enableAbove } ?? true
    }

    static func rowId(for sessionId: String) -> String { rowPrefix + sessionId }

    /// The session behind a row id: a mirror row's id without its prefix,
    /// any other row's id as it is.
    static func sessionId(ofRow rowId: String) -> String {
        rowId.hasPrefix(rowPrefix) ? String(rowId.dropFirst(rowPrefix.count)) : rowId
    }

    /// - Parameters:
    ///   - sessions: chats that may be in the section. Only those in `unread`
    ///     matter, so callers may pass just those.
    ///   - unread: id -> when it first became unread.
    ///   - readAt: [FEAT-261025-01] id -> when it was read, for the chats
    ///     read in the section and still kept there (the store drops them
    ///     30 minutes after, see UnreadRetention). An id also in `unread` is
    ///     unread.
    ///   - aboveFoldCount: [FEAT-261028-02] pinned chats plus group cards
    ///     (`aboveFoldCount(sessions:folders:)`); the section is off unless
    ///     it is above `enableAbove`. nil: no such rule.
    static func partition(sessions: [Session],
                          folders: [Folder],
                          unread: [String: Double],
                          readAt: [String: Double] = [:],
                          searchActive: Bool,
                          enabled: Bool,
                          maxVisible: Int,
                          collapsed: Bool,
                          showAll: Bool,
                          aboveFoldCount: Int? = nil) -> Output {
        let off = Output(section: nil, mirroredIds: [])
        guard enabled, !searchActive, aboveFoldAllows(aboveFoldCount),
              !(unread.isEmpty && readAt.isEmpty) else { return off }
        let folderNames = Dictionary(folders.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        func newestFirst(_ key: [String: Double]) -> (Session, Session) -> Bool {
            { a, b in
                let ka = key[a.id] ?? 0, kb = key[b.id] ?? 0
                if ka != kb { return ka > kb }
                if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
                return a.id < b.id
            }
        }
        var seen: Set<String> = []
        let candidates = sessions
            .filter { !$0.isChild && unread[$0.id] != nil && seen.insert($0.id).inserted }
            .sorted(by: newestFirst(unread))
        // Read rows come after every unread row, most recently read first,
        // so a read chat never holds the top.
        let read = sessions
            .filter { !$0.isChild && unread[$0.id] == nil && readAt[$0.id] != nil && seen.insert($0.id).inserted }
            .sorted(by: newestFirst(readAt))
            .prefix(maxRead)
        guard !candidates.isEmpty || !read.isEmpty else { return off }

        func source(_ s: Session) -> Source {
            if let fid = s.folderId, let name = folderNames[fid] { return .folder(id: fid, name: name) }
            return s.isPinned ? .pinned : .none
        }

        let limit = showAll ? candidates.count : max(1, maxVisible)
        let visible = candidates.prefix(limit)
        let rows = visible.map { Row(id: $0.id, source: source($0)) }
            + read.map { Row(id: $0.id, source: source($0), isRead: true) }
        let section = Section(
            rows: collapsed ? [] : rows,
            hiddenCount: collapsed ? 0 : max(0, candidates.count - limit),
            totalUnread: candidates.count,
            readCount: read.count,
            collapsed: collapsed)
        return Output(section: section, mirroredIds: Set(candidates.map(\.id) + read.map(\.id)))
    }

    /// [FEAT-261107-09] The Recent section (shared spec v2, the `recent`
    /// block). A chat is in it when it is unread (never expires), running
    /// now, or has a local activity time in `activeAt` (the store drops one
    /// an hour after the last activity, see RecentRetention). Unread rows
    /// come first by unreadAt, then every other member by activeAt, newest
    /// first - a running row is not lifted. One size limit over the whole
    /// list: rows past `maxVisible` go behind "Show N More", unread or not.
    /// - Parameters:
    ///   - activeAt: id -> last local activity (never session.updatedAt,
    ///     which sync merges and restores move).
    ///   - running: chats running now.
    static func partitionRecent(sessions: [Session],
                                folders: [Folder],
                                unread: [String: Double],
                                activeAt: [String: Double],
                                running: Set<String>,
                                searchActive: Bool,
                                enabled: Bool,
                                maxVisible: Int,
                                collapsed: Bool,
                                showAll: Bool,
                                aboveFoldCount: Int? = nil) -> Output {
        let off = Output(section: nil, mirroredIds: [])
        guard enabled, !searchActive, aboveFoldAllows(aboveFoldCount),
              !(unread.isEmpty && activeAt.isEmpty && running.isEmpty) else { return off }
        let folderNames = Dictionary(folders.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        func newestFirst(_ key: [String: Double]) -> (Session, Session) -> Bool {
            { a, b in
                let ka = key[a.id] ?? 0, kb = key[b.id] ?? 0
                if ka != kb { return ka > kb }
                if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
                return a.id < b.id
            }
        }
        func source(_ s: Session) -> Source {
            if let fid = s.folderId, let name = folderNames[fid] { return .folder(id: fid, name: name) }
            return s.isPinned ? .pinned : .none
        }
        var seen: Set<String> = []
        let unreadRows = sessions
            .filter { !$0.isChild && unread[$0.id] != nil && seen.insert($0.id).inserted }
            .sorted(by: newestFirst(unread))
        let rest = sessions
            .filter { s in
                !s.isChild && unread[s.id] == nil && (activeAt[s.id] != nil || running.contains(s.id))
                    && seen.insert(s.id).inserted
            }
            .sorted(by: newestFirst(activeAt))
        guard !unreadRows.isEmpty || !rest.isEmpty else { return off }

        let rows = unreadRows.map { Row(id: $0.id, source: source($0), isRunning: running.contains($0.id)) }
            + rest.map { s in
                let isRunning = running.contains(s.id)
                return Row(id: s.id, source: source(s), isRead: !isRunning, isRunning: isRunning)
            }
        let limit = showAll ? rows.count : max(1, maxVisible)
        let section = Section(
            rows: collapsed ? [] : Array(rows.prefix(limit)),
            hiddenCount: collapsed ? 0 : max(0, rows.count - limit),
            totalUnread: unreadRows.count,
            readCount: rest.count,
            collapsed: collapsed)
        return Output(section: section, mirroredIds: Set(rows.map(\.id)))
    }
}
// END UnreadPartition

// BEGIN UnreadRetention
/// [FEAT-261025-01] How long a chat read in the Unread section keeps its
/// mirror row there, in the read style.
///
/// [FIX-261030-18] One rule: a read row leaves `defaultSeconds` (30 minutes; [UI-261031-02], 15 before)
/// after it was read, on time - a timer for the earliest read row in the
/// foreground (`nextExpiry` / `expire`), and a sweep at a return to the
/// foreground and at a cold start for the ones whose time passed while the
/// app was away. Running does not matter any more: a kept chat that starts
/// running keeps its read row to the end of its 30 minutes (the release on
/// running, its debounce and the runStart / runEnd / tick events are gone).
///
/// An unread chat never expires. A chat turned unread again (a new reply,
/// Mark as Unread, an Undo of Mark All as Read) loses its read time at once,
/// so a timer armed for it finds nothing to drop; and every expiry looks at
/// the current unread set again before dropping anything, so a reply that
/// lands at the same moment always wins. Read again later, it counts 30
/// minutes from that read. Reading a kept chat again does not extend it.
enum UnreadRetention {
    static let defaultSeconds: Double = 30 * 60

    /// The read rows whose time is up at `now`: read, not unread again, and
    /// read at least `retention` ago.
    static func expired(readAt: [String: Double], unread: Set<String>, now: Double, retention: Double) -> Set<String> {
        Set(readAt.filter { !unread.contains($0.key) && now - $0.value >= retention }.keys)
    }

    /// When the next read row's time is up: the earliest `readAt + retention`
    /// of a read row that is not unread again. nil: nothing to wait for.
    static func nextExpiry(readAt: [String: Double], unread: Set<String>, retention: Double) -> Double? {
        readAt.filter { !unread.contains($0.key) }.values.min().map { $0 + retention }
    }

    /// At a return to the foreground or a cold start: the read rows still
    /// within `retention` of `now` (an unread one is never dropped here).
    static func sweep(readAt: [String: Double], unread: Set<String> = [], now: Double, retention: Double) -> [String: Double] {
        let gone = expired(readAt: readAt, unread: unread, now: now, retention: retention)
        return readAt.filter { !gone.contains($0.key) }
    }

    /// The rules as one state machine: the reference the shared cases run
    /// against, and what SessionBadgeStore (unread, readAt, the expiry timer)
    /// and the macOS sidebar implement.
    struct State: Equatable {
        var unread: [String: Double] = [:]
        var readAt: [String: Double] = [:]
        /// What Mark All as Read cleared, for Undo.
        var undo: [String: Double]? = nil
    }

    enum Event: Equatable {
        /// A reply landed while away, or Mark as Unread. A chat already
        /// unread keeps its first time. A kept read row loses its read time:
        /// it is an unread row again, and no expiry applies to it.
        case unread(String, at: Double)
        /// Opened from either row, or Mark as Read. Only an unread chat gets
        /// a read time, so reading a kept chat again does not extend its stay.
        case read(String, at: Double)
        case markAllRead(at: Double)
        /// Undo of Mark All as Read: back to unread with the old times, and
        /// their read times from the Mark All go.
        case undo
        /// The expiry timer: read rows whose 30 minutes are up leave, judged
        /// against the unread set as it is now.
        case expire(at: Double, retention: Double)
        /// background -> active.
        case foreground(at: Double, retention: Double)
        case coldStart(at: Double, retention: Double)
    }

    static func reduce(_ s: State, _ e: Event) -> State {
        var s = s
        switch e {
        case .unread(let id, let at):
            if s.unread[id] == nil { s.unread[id] = at }
            s.readAt.removeValue(forKey: id)
        case .read(let id, let at):
            guard s.unread.removeValue(forKey: id) != nil else { break }
            s.readAt[id] = at
        case .markAllRead(let at):
            s.undo = s.unread
            for id in s.unread.keys { s.readAt[id] = at }
            s.unread = [:]
        case .undo:
            for (id, at) in s.undo ?? [:] where s.unread[id] == nil {
                s.unread[id] = at
                s.readAt.removeValue(forKey: id)
            }
            s.undo = nil
        case .expire(let at, let retention), .foreground(let at, let retention):
            s.readAt = sweep(readAt: s.readAt, unread: Set(s.unread.keys), now: at, retention: retention)
        case .coldStart(let at, let retention):
            s.readAt = sweep(readAt: s.readAt, unread: Set(s.unread.keys), now: at, retention: retention)
            s.undo = nil
        }
        return s
    }
}
// END UnreadRetention

// BEGIN RecentRetention
/// [FEAT-261107-09] How long a chat stays in the Recent section, as one
/// state machine (shared spec v2, `recent.lifecycle`): what SessionBadgeStore
/// and the macOS sidebar implement.
///
/// `activeAt` is the chat's last LOCAL activity - a reply landing, a read of
/// an unread chat, Mark All as Read, a run starting or ending, a message
/// written on this device - kept with the unread marks, never synced. Not
/// session.updatedAt: iCloud merges, backup restores and the Handoff import
/// move that without anyone touching the chat here. A read, idle chat leaves
/// `windowSeconds` after its last activity; an unread or running chat never
/// expires. Opening a chat that is not unread is not activity, so reading a
/// chat again does not keep it longer; new activity does.
enum RecentRetention {
    static let windowSeconds: Double = 60 * 60

    struct State: Equatable {
        var unread: [String: Double] = [:]
        var activeAt: [String: Double] = [:]
        var running: Set<String> = []
        /// What Mark All as Read cleared, for Undo.
        var undo: [String: Double]? = nil
    }

    enum Event: Equatable {
        /// A reply landed while away, or Mark as Unread. A chat already
        /// unread keeps its first time. Activity.
        case unread(String, at: Double)
        /// Opened, or Mark as Read: activity only for an unread chat.
        case read(String, at: Double)
        case markAllRead(at: Double)
        /// Undo of Mark All as Read: unread again with the old times;
        /// activity times stay.
        case undo
        /// Any other local change of the chat (a message written here, a
        /// rename, a new chat).
        case active(String, at: Double)
        case runStart(String, at: Double)
        case runEnd(String, at: Double)
        /// An iCloud merge, an import or a restore touched the chat: not
        /// activity, nothing changes.
        case remoteUpdate(String, at: Double)
        /// The expiry timer, judged against the unread and running sets now.
        case expire(at: Double, retention: Double)
        /// background -> active.
        case foreground(at: Double, retention: Double)
        /// Nothing runs after a relaunch: running is cleared first.
        case coldStart(at: Double, retention: Double)
    }

    /// Activity times only move forward.
    static func bump(_ activeAt: inout [String: Double], _ id: String, at: Double) {
        activeAt[id] = max(activeAt[id] ?? at, at)
    }

    /// The members whose hour is up at `now`: neither unread nor running,
    /// last active at least `retention` ago.
    static func expired(activeAt: [String: Double], unread: Set<String>, running: Set<String>,
                        now: Double, retention: Double) -> Set<String> {
        Set(activeAt.filter { !unread.contains($0.key) && !running.contains($0.key) && now - $0.value >= retention }.keys)
    }

    /// When the next member's hour is up. nil: nothing to wait for.
    static func nextExpiry(activeAt: [String: Double], unread: Set<String>, running: Set<String>,
                           retention: Double) -> Double? {
        activeAt.filter { !unread.contains($0.key) && !running.contains($0.key) }.values.min().map { $0 + retention }
    }

    static func sweep(activeAt: [String: Double], unread: Set<String>, running: Set<String>,
                      now: Double, retention: Double) -> [String: Double] {
        let gone = expired(activeAt: activeAt, unread: unread, running: running, now: now, retention: retention)
        return activeAt.filter { !gone.contains($0.key) }
    }

    static func reduce(_ s: State, _ e: Event) -> State {
        var s = s
        switch e {
        case .unread(let id, let at):
            if s.unread[id] == nil { s.unread[id] = at }
            bump(&s.activeAt, id, at: at)
        case .read(let id, let at):
            guard s.unread.removeValue(forKey: id) != nil else { break }
            bump(&s.activeAt, id, at: at)
        case .markAllRead(let at):
            s.undo = s.unread
            for id in s.unread.keys { bump(&s.activeAt, id, at: at) }
            s.unread = [:]
        case .undo:
            for (id, at) in s.undo ?? [:] where s.unread[id] == nil { s.unread[id] = at }
            s.undo = nil
        case .active(let id, let at):
            bump(&s.activeAt, id, at: at)
        case .runStart(let id, let at):
            s.running.insert(id)
            bump(&s.activeAt, id, at: at)
        case .runEnd(let id, let at):
            s.running.remove(id)
            bump(&s.activeAt, id, at: at)
        case .remoteUpdate:
            break
        case .expire(let at, let retention), .foreground(let at, let retention):
            s.activeAt = sweep(activeAt: s.activeAt, unread: Set(s.unread.keys), running: s.running,
                               now: at, retention: retention)
        case .coldStart(let at, let retention):
            s.running = []
            s.undo = nil
            s.activeAt = sweep(activeAt: s.activeAt, unread: Set(s.unread.keys), running: [],
                               now: at, retention: retention)
        }
        return s
    }
}
// END RecentRetention

// BEGIN UnreadListDiff
/// What changed between two layouts of the home list, as the design's
/// section 10.4 contract: which mirror rows came into or left the Unread
/// section, which rows only changed style (the red dot), which headers
/// appeared. [FEAT-261024-06] With mirror rows nothing moves between
/// sections: a mirror row is inserted or deleted, the chat's own row only
/// gets an update. [FEAT-261025-01] Inside the section a mirror row can move
/// (read: down below the unread rows; unread again: back up), never out. The List animates the
/// change itself (rows keep their ids); this names what it is about to do, so
/// the coalescer can pick the animation, flash the rows that arrived, and log
/// the batch.
enum UnreadListDiff {
    struct Row: Equatable {
        var id: String
        var isUnread: Bool = false
    }

    struct Section: Equatable {
        /// "unread", "pinned", "f:<folderId>", "d:<label>"
        var id: String
        /// Whether its header is on screen. The Unread section is always in
        /// the model; it only shows or hides its header.
        var headerVisible: Bool = true
        var rows: [Row] = []
        var unreadCount: Int = 0
        var hiddenCount: Int = 0
    }

    enum Op: Equatable {
        case reset
        case headerInsert(String)
        case headerDelete(String)
        case delete(id: String, from: String)
        case insert(id: String, to: String, index: Int)
        case move(id: String, from: String, to: String, index: Int)
        case update(id: String)
        case sectionUpdate(String)
    }

    enum DiffError: Error, Equatable { case duplicateId(String) }

    static func ids(_ model: [Section]) throws -> [String: (section: String, index: Int, row: Row)] {
        var out: [String: (section: String, index: Int, row: Row)] = [:]
        for s in model {
            for (i, r) in s.rows.enumerated() {
                if out[r.id] != nil { throw DiffError.duplicateId(r.id) }
                out[r.id] = (s.id, i, r)
            }
        }
        return out
    }

    /// `reset` alone when the search or the setting flipped: the whole list
    /// changes at once and is not animated row by row. A row that was off
    /// screen before (collapsed group, behind "Show more") and is now visible
    /// is an insert, not a move. Order follows the contract: header deletes,
    /// deletes, header inserts, inserts, moves, updates, section updates.
    static func diff(before: [Section], after: [Section], reset: Bool = false) throws -> [Op] {
        let b = try ids(before)
        let a = try ids(after)
        if reset { return [.reset] }
        var ops: [Op] = []
        let beforeSections = Dictionary(before.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        let afterSections = Dictionary(after.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })

        for s in before where s.headerVisible && afterSections[s.id]?.headerVisible != true {
            ops.append(.headerDelete(s.id))
        }
        for s in before {
            for r in s.rows.reversed() where a[r.id] == nil {
                ops.append(.delete(id: r.id, from: s.id))
            }
        }
        for s in after where s.headerVisible && beforeSections[s.id]?.headerVisible != true {
            ops.append(.headerInsert(s.id))
        }
        var moves: [Op] = []
        for s in after {
            // Same-section rows: only those outside the longest run that kept
            // its relative order count as moved.
            let stayed = s.rows.filter { b[$0.id]?.section == s.id }.map(\.id)
            let beforeOrder = (beforeSections[s.id]?.rows ?? []).map(\.id).filter { stayed.contains($0) }
            let kept = Set(longestCommonSubsequence(beforeOrder, stayed))
            for (i, r) in s.rows.enumerated() {
                guard let old = b[r.id] else {
                    ops.append(.insert(id: r.id, to: s.id, index: i))
                    continue
                }
                if old.section != s.id || !kept.contains(r.id) {
                    moves.append(.move(id: r.id, from: old.section, to: s.id, index: i))
                }
            }
        }
        ops += moves
        for s in after {
            for r in s.rows {
                if let old = b[r.id], old.row.isUnread != r.isUnread {
                    ops.append(.update(id: r.id))
                }
            }
        }
        for s in after {
            guard let old = beforeSections[s.id] else { continue }
            if old.unreadCount != s.unreadCount || old.hiddenCount != s.hiddenCount {
                ops.append(.sectionUpdate(s.id))
            }
        }
        return ops
    }

    /// Mirror rows of chats that turned unread in this change: they get the
    /// one-off highlight after they land. A mirror row that only came out
    /// from behind "Show N More" (another one left) or back with Undo of a
    /// chat already unread is not an arrival. [FEAT-261025-01] A kept read
    /// row that turns unread again is one, though it is a move or an update
    /// rather than an insert: it goes back up among the unread rows.
    static func arrivals(_ ops: [Op], before: [Section], after: [Section]) -> [String] {
        var wasUnread: Set<String> = []
        for s in before { for r in s.rows where r.isUnread { wasUnread.insert(UnreadPartition.sessionId(ofRow: r.id)) } }
        var touched: Set<String> = []
        for op in ops {
            switch op {
            case .insert(let id, "unread", _), .move(let id, _, "unread", _), .update(let id): touched.insert(id)
            default: continue
            }
        }
        let rows = after.first { $0.id == "unread" }?.rows ?? []
        return rows.filter {
            $0.isUnread && touched.contains($0.id) && !wasUnread.contains(UnreadPartition.sessionId(ofRow: $0.id))
        }.map(\.id)
    }

    /// [FIX-261023-02] rule 3: every id gets at most one structural op in a
    /// batch (insert, delete or move). True for any diff of unique ids; the
    /// tests hold every case to it.
    static func oneStructuralOpPerId(_ ops: [Op]) -> Bool {
        var seen: Set<String> = []
        for op in ops {
            let id: String
            switch op {
            case .insert(let i, _, _), .delete(let i, _), .move(let i, _, _, _): id = i
            default: continue
            }
            if !seen.insert(id).inserted { return false }
        }
        return true
    }

    /// Ops that move or add rows (what the List animates structurally).
    static func structuralCount(_ ops: [Op]) -> Int {
        ops.filter {
            switch $0 {
            case .insert, .move, .delete: return true
            default: return false
            }
        }.count
    }

    /// O(n * m): callers diff the Unread section and the rows entering or
    /// leaving it, not the whole library. Past `lcsLimit` rows the order is
    /// taken as kept (no moves reported) rather than paying the table.
    static let lcsLimit = 200

    private static func longestCommonSubsequence(_ x: [String], _ y: [String]) -> [String] {
        guard !x.isEmpty, !y.isEmpty else { return [] }
        guard x.count <= lcsLimit, y.count <= lcsLimit else { return y }
        var table = Array(repeating: Array(repeating: 0, count: y.count + 1), count: x.count + 1)
        for i in stride(from: x.count - 1, through: 0, by: -1) {
            for j in stride(from: y.count - 1, through: 0, by: -1) {
                table[i][j] = x[i] == y[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var out: [String] = []
        var i = 0, j = 0
        while i < x.count, j < y.count {
            if x[i] == y[j] { out.append(x[i]); i += 1; j += 1 }
            else if table[i + 1][j] >= table[i][j + 1] { i += 1 }
            else { j += 1 }
        }
        return out
    }
}
// END UnreadListDiff
