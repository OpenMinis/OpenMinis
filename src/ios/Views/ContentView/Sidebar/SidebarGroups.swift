//
//  SidebarGroups.swift
//  Minis - home screen (session list, navigation, settings entry)
//
//  The sidebar's data model: SidebarGroup (one date bucket or folder section,
//  ids only so the list diffs cheaply), FolderGlyph, and the memo key / box
//  that lets an unchanged session list reuse the previous grouping.
//
//  Map of the ContentView files: ContentView/ContentView.swift.
//

import SwiftUI

/// One sidebar section: a date bucket (folderId == nil) or a folder section.
/// Equatable and cheap on purpose — the sidebar ForEach diffs this on every
/// transaction flush, so it must stay a [String] + small scalars, never a
/// [ChatSession] ([T-ios-session-list-equatable-jank]).
struct SidebarGroup: Equatable, Identifiable {
    /// [T-ios-sidebar-foreach-index-id] Stable identity for the section ForEach.
    ///
    /// The list was keyed by `\.offset` — the array INDEX. Group order is not
    /// stable: `groupedSessionIDs` emits "Pinned" only when a pinned session
    /// exists, folder groups sort by pin state and newest member, and date
    /// buckets appear and disappear as sessions age. Pinning one chat, or a
    /// background sync bumping a folder's newest `updatedAt`, renumbers every
    /// group after it, so SwiftUI sees the sections it already has under new
    /// identities and rebuilds them as remove+insert rather than an update.
    ///
    /// That is the churn the 2026-08-26 crash lands in: EXC_BAD_ACCESS in
    /// `assignWithTake for ForEachState.LazyEdits` inside a graph transaction,
    /// i.e. a double release while ForEach applied its edit list. The
    /// folderId/label pair is what actually names a group, and it survives
    /// reordering — an update stays an update.
    var id: String {
        if isUnreadSection { return Self.unreadSectionId }
        return folderId.map { "f:\($0)" } ?? "b:\(label)"
    }

    /// [FEAT-261024-04] The Unread section's group: always the FIRST group,
    /// present even with nothing in it (no rows at all then), so it appearing
    /// or emptying is only rows coming and going, never a section insert,
    /// delete or move ([FIX-261023-02]).
    static let unreadSectionId = "u:unread"
    var isUnreadSection = false

    var label: String            // English key for date buckets; folder name otherwise

    /// Member session ids, in display order. Emptied when the folder is
    /// collapsed.
    ///
    /// [T-ios-foreach-lazyedits-dup-guard] DEFENSIVE: writes are de-duplicated,
    /// first occurrence wins. This is NOT a diagnosed fix — see the property's
    /// full rationale on `dedupedPreservingOrder` below.
    ///
    /// The invariant lives here, on the property, rather than at the two
    /// construction sites, so a third site added later cannot bypass it and so
    /// the `g.ids = []` collapse write is covered by the same rule.
    var ids: [String] {
        get { _ids }
        set { _ids = Self.dedupedPreservingOrder(newValue) }
    }
    private var _ids: [String] = []

    /// First occurrence wins, order otherwise untouched.
    ///
    /// Why this guard exists: the sidebar renders members with
    /// `ForEach(group.ids, id: \.self)`, i.e. keyed by the session id itself.
    /// A repeated id would hand SwiftUI two rows with the SAME identity inside
    /// one ForEach, which is a documented trigger for the double release this
    /// app has already crashed on twice —
    /// `assignWithTake for ForEachState.LazyEdits` →
    /// `_swift_release_dealloc`, EXC_BAD_ACCESS / KERN_PROTECTION_FAILURE at
    /// 0x24 (2026-08-26 on iOS 26.6.1, again 2026-09-17 on iOS 27.0, both
    /// iPhone18,1).
    ///
    /// Honest status: an audit on 2026-09-17 could NOT find a way to reach a
    /// duplicate. `groupedSessions` partitions with `continue`/`else if`,
    /// `filteredSessions` is a filter, both writes to `sessions` are
    /// @MainActor from `listSessions()`, and ChatStore's incremental
    /// `patchedSessionList` appends at most one row per cached entry. The
    /// crashing stack carries no app frames at all (frames 0-39 are
    /// libswiftCore / SwiftUICore / AttributeGraph / UIKitCore), so the .ips
    /// cannot name the offending view either. This is therefore a cheap
    /// backstop against one specific, known-fatal input shape — not a claim
    /// about the cause.
    ///
    /// If the crash STOPS after this ships, duplicates were reachable and the
    /// real bug is whatever produced them (a merge/restore path appending
    /// without deduping is the likeliest candidate); the `#if DEBUG` report in
    /// `computeGroupedSessionIDs` is what would name it. If the crash
    /// CONTINUES, duplicate identity was not the trigger and this guard should
    /// stay only as belt-and-braces while the search moves elsewhere.
    /// Explicit memberwise-equivalent init. Needed because the private `_ids`
    /// backing store suppresses the synthesised one, and required anyway so
    /// every construction path goes through the de-duplicating setter.
    init(label: String, ids: [String], folderId: String? = nil) {
        self.label = label
        self.folderId = folderId
        self.ids = ids          // via the setter — dedup applies here too
    }

    static func dedupedPreservingOrder(_ input: [String]) -> [String] {
        // Fast path: the overwhelmingly common case is already unique, and
        // this runs inside a hot AttributeGraph aggregation pass.
        var seen = Set<String>(minimumCapacity: input.count)
        var hasDuplicate = false
        for id in input where !seen.insert(id).inserted {
            hasDuplicate = true
            break
        }
        guard hasDuplicate else { return input }

        seen.removeAll(keepingCapacity: true)
        var out: [String] = []
        out.reserveCapacity(input.count)
        for id in input where seen.insert(id).inserted {
            out.append(id)
        }
        return out
    }
    var folderId: String? = nil
    var totalCount: Int = 0      // member count incl. hidden-by-collapse rows
    var glyphs: [FolderGlyph] = []   // newest 4 members' category glyphs (the group tile)
    var anyUnread = false
    var anyActive = false
    /// [UI-261023-05] Avatar colour of the newest running member (members are
    /// newest-first, as on the tile); nil when it has no category colour of
    /// its own. Tints the folded group's loading border.
    var activeTint: Color? = nil
    var anyPaused = false
    /// [FEAT-261026-20] A member has a user_ask card waiting for an answer
    /// (UserAskPendingIndex; live, no 24 h window).
    var anyAwaitingAnswer = false
    var isCollapsed = false
    var isFolderPinned = false
    var latestDate: Date? = nil      // newest member updatedAt (nil = empty folder)
    var summaryTitle: String? = nil  // newest member's title, for the subtitle line
    /// [T-folder-summary-lock] The member `summaryTitle` came from, so the
    /// line can be blurred while that session is Face ID locked.
    var summarySessionId: String? = nil
    /// True on the FIRST folder group only: renders the "Groups" divider
    /// label (styled like the date-bucket headers) above the folder block.
    var showsGroupsHeader = false
    /// [T-search-folder-pages] Members of an expanded folder not yet shown
    /// (search matches, or [T-folder-pages] members in the normal list);
    /// > 0 renders the "Show more" row below `ids`.
    var hiddenMatchCount = 0
    /// [T-folder-pages] Pages `ids` currently holds (0 = not paged: collapsed,
    /// a date bucket, or select mode). "Show more" adds one to THIS value, not
    /// to the stored count, which a reveal may have overridden.
    var pagesShown = 0

    // [FEAT-261024-04] Unread section only.
    /// The section has something in it: its header row is shown.
    var showsUnreadHeader = false
    /// Unread chats in it (the header's count).
    var unreadTotal = 0
    /// Rows behind "Show N More".
    var unreadHiddenCount = 0
    /// Where each mirrored chat lives (by session id), for its source label.
    var unreadSources: [String: UnreadPartition.Source] = [:]

    /// The member row that closes the folder card (bottom segment). With a
    /// "Show more" row below, that row closes it instead.
    func isLastMemberRow(_ id: String) -> Bool { hiddenMatchCount == 0 && id == ids.last }

    /// [FEAT-261024-04] The Unread section's group: `partition` nil means no
    /// section (no rows, no header), but the group itself is still there.
    /// [FEAT-261024-06] Its `ids` are the mirror rows' own ids
    /// ("unread:<sessionId>"), so a chat that is both here and in its place
    /// is two distinct identities to ForEach and the List; rows map them back
    /// with `UnreadPartition.sessionId(ofRow:)`.
    static func unreadSection(_ section: UnreadPartition.Section?) -> SidebarGroup {
        var g = SidebarGroup(label: "Unread", ids: section?.rows.map(\.rowId) ?? [])
        g.isUnreadSection = true
        guard let section else { return g }
        g.showsUnreadHeader = true
        g.isCollapsed = section.collapsed
        g.unreadTotal = section.totalUnread
        g.unreadHiddenCount = section.hiddenCount
        g.unreadSources = Dictionary(section.rows.map { ($0.id, $0.source) }, uniquingKeysWith: { a, _ in a })
        return g
    }
}

/// One section of a sidebar List: the group, its position, and the identity
/// the section ForEach keys it by.
///
/// [FIX-261023-02] On iOS 16 the key is the POSITION, not `group.id`.
/// iOS 16's List (a UICollectionView underneath) turns a section reorder into
/// one batch update that holds both a section insert and a section move to
/// the same index, and UIKit aborts: NSInternalInconsistencyException
/// "attempt to perform an insert and a move to the same section (0)" from
/// `_endItemAnimationsWithInvalidationContext` (iPhone14,3 on 16.6.1, builds
/// 10 and 11, INV-261023-03). Sections reorder whenever a folder's newest
/// member changes - a send, a reply finishing, a sync - so a folder that was
/// not first jumps to section 0. Keyed by position, sections never move:
/// only the last ones are inserted or removed, and the rows (keyed by session
/// id) move between sections instead, which UIKit accepts. iOS 16 loses the
/// section-move animation, nothing else.
///
/// iOS 17+ keeps `group.id`: an index key there brings back the
/// ForEachState.LazyEdits double release that c86add406 fixed on iOS 26/27
/// ([T-ios-sidebar-foreach-index-id]).
struct SidebarSectionSlot: Identifiable {
    let index: Int
    let group: SidebarGroup
    let id: String

    static let keysByPosition: Bool = {
        if #available(iOS 17.0, *) { return false }
        return true
    }()

    static func slots(_ groups: [SidebarGroup],
                      byPosition: Bool = keysByPosition) -> [SidebarSectionSlot] {
        groups.enumerated().map { index, group in
            SidebarSectionSlot(index: index, group: group,
                               id: byPosition ? "p:\(index)" : group.id)
        }
    }
}

/// A single composed-icon glyph. Small struct instead of a tuple because
/// tuples can't satisfy Equatable inside SidebarGroup's array.
struct FolderGlyph: Equatable {
    var systemName: String
    var color: Color

    /// [PAR-261022-01] Members a group tile shows, WeChat style (Windows
    /// `MEMBER_TILE_MAX`): four stay legible at 44pt.
    static let memberTileMax = 4

    /// The group tile's cells: the newest `memberTileMax` members, newest
    /// first, one cell each - not deduplicated by category, so the tile
    /// follows the members as their order changes (Windows `member_tile`).
    /// `members` must be newest-first; sub-agent chats never reach the home
    /// list, so they are never members.
    /// [UI-261023-05] A running member's colour for the group's loading
    /// border: its category avatar colour, or nil when the category is unset
    /// or unknown (the grey fallback avatar), so the border uses the accent.
    static func loadingTint(for category: String?) -> Color? {
        let icon = sessionCategoryIcon(for: category)
        return icon == sessionCategoryIcon(for: nil) ? nil : icon.color
    }

    /// [UI-261023-02] Running state is not passed through to the cells any
    /// more: the whole tile's border spins instead (`FolderLoadingBorder`).
    static func memberTile(_ members: [ChatSession]) -> [FolderGlyph] {
        members.prefix(memberTileMax).map { s in
            let icon = sessionCategoryIcon(for: s.category)
            return FolderGlyph(systemName: icon.systemName, color: icon.color)
        }
    }
}

/// Projection of EXACTLY the per-session fields the sidebar grouping reads —
/// the memo key's session component. Deliberately excludes `lastMessage`
/// (the expensive field at the heart of [T-ios-session-list-equatable-jank]);
/// comparing N of these is a handful of short-string compares per element,
/// far cheaper than re-running the grouping.
struct SidebarSessionKey: Equatable {
    let id: String
    let updatedAt: Date
    let pinnedAt: Date?
    let isPinned: Bool
    let folderId: String?
    let category: String?
    let title: String?
}

/// Every input `groupedSessionIDs` depends on. Compared (not hashed) so a
/// hit is provably identical input — no collision risk. The badge/activity
/// sets are IN the key on purpose: they're both the aggregation inputs and
/// the invalidation signal (a badge aging past the 24h window changes the
/// freshly-built set, which misses the memo — same "next ambient refresh"
/// timing the unmemoized per-member query had). `dayStamp` invalidates the
/// date buckets when the calendar day flips.
struct SidebarGroupsMemoKey: Equatable {
    let sessions: [SidebarSessionKey]
    let folders: [ChatFolder]
    let collapsedFolderIds: Set<String>
    let pendingDraftId: String?
    let pendingDraftFolderId: String?
    let isSearching: Bool
    let searchResultsActive: Bool
    let searchMatchedFolderIds: Set<String>
    let searchFolderPages: [String: Int]
    /// [T-folder-pages] Normal-list pages; empty while search results show.
    let folderPages: [String: Int]
    /// [T-search-folder-collapse] Search-only collapse; empty outside search.
    let searchCollapsedFolderIds: Set<String>
    /// Select mode shows every member (no normal-list paging).
    let isSelecting: Bool
    /// [T-folder-pages] Sessions that must stay visible inside a paged folder.
    let revealIds: Set<String>
    let unreadIds: Set<String>
    /// [FEAT-261024-04] The Unread section's inputs: the applied snapshot
    /// (unread times) and its settings and fold.
    let unreadSnapshot: UnreadSnapshot
    let unreadSectionEnabled: Bool
    let unreadMaxVisible: Int
    let unreadCollapsed: Bool
    let unreadShowAll: Bool
    let freshCornerIds: Set<String>
    /// [FEAT-261026-20] Chats with a user_ask card waiting for an answer.
    let awaitingAnswerIds: Set<String>
    let activeIds: Set<String>
    let dayStamp: Date
}

/// Reference-type memo box held in @State: mutating its contents during a
/// body evaluation is legal (no observed value changes, so no re-entrant
/// invalidation), and identity survives ContentView struct re-inits. A memo
/// hit returns the SAME [SidebarGroup] array instance, so the downstream
/// ForEach diff takes the identical-storage fast path instead of comparing
/// element-wise.
final class SidebarGroupsMemo {
    var key: SidebarGroupsMemoKey?
    var groups: [SidebarGroup] = []
}
