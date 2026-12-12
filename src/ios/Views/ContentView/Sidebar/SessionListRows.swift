import SwiftUI

// MARK: - [T-home-list-lazy-rows] One concrete row per session id

// Why these are named structs and not inline row builders:
//
// A List only builds the rows on screen if it can count rows WITHOUT running
// their content - which it can when every ForEach element is statically one
// view. The home list's elements were `if let session = sessionForRow(id) { … }`
// (zero or one view) and, on iPhone, an `AnyView` (any number of views), so
// every ContentView body pass ran all ~4,700 row closures to count them. Field
// log 2026-10-03 22:08-22:23 (1.15, 4,722 sessions): "one pass resolved 4707 of
// 4707 rows" on every pass, and a 240-420 ms [MainStall] on 24 of 29 pushes into
// a chat and on returning home - the hitch the user saw on every back swipe.
//
// Each struct is exactly one view of a fixed type, so the ForEach row count is
// `ids.count` and only visible rows are built. The struct is also the type
// boundary that f8012dfa4 needed: the parent's type names only the struct, and
// the 8-modifier chain lives in the struct's own body type, so stackList's
// metadata stays shallow without the AnyView that made rows uncountable.
//
// All inputs are values (no closures capturing ContentView - see
// [T-ios-crash-contextmenu-uaf]); the menu goes through the same
// SessionMenuActionChannel as before.

/// iPhone (compact, `stackList`) row: a tap opens the session through
/// `SessionMenuActionChannel` (`.open`), which replaces the navigation path.
///
/// [T-nav-ghost-row-link] This used to be a hidden `NavigationLink(value:)` in
/// the row's background. After a session had been opened from its row and the
/// user swiped back, the next PROGRAMMATIC push (a new chat from the FAB or a
/// folder card) brought that session back underneath the new chat, so Back had
/// to be pressed twice. The mechanism - the List's value link being re-applied
/// to the path - is inferred from the log below (nothing in the app writes that
/// element; no deferred navigation was pending), not reproduced in isolation. Field log
/// 2026-10-04 12:31-12:33: FD704863 entered from its row (no openSession line),
/// swiped back (nav depth=0), then a new chat logged `nav depth=2` with
/// FD704863's view rebuilt under the draft; new chats whose previous entry was a
/// programmatic push stayed at depth 1. With no value links in the list, every
/// push from the home list goes through the app's own path writes.
struct SessionStackRow: View {
    let session: ChatSession
    let isActive: Bool
    let isSuspended: Bool
    let highlightQuery: String?
    let matchSnippet: String?
    let isRegeneratingTitle: Bool
    let inFolder: Bool
    let isLastInFolder: Bool
    /// [FIX-261103-10] A drag is over this row's folder: the member rows
    /// light up with the card, the same area that takes the drop.
    var isDropTarget = false
    /// [FEAT-261024-04] Set for a chat's mirror row in the Unread section:
    /// where the chat lives. nil everywhere else.
    var unreadSource: UnreadPartition.Source? = nil
    /// The chat is unread (the menu offers Mark as Read, else Mark as Unread).
    var isUnread = false
    let menuActions: SessionMenuActionChannel

    var body: some View {
        let _ = HomeListPerf.rowBuilt()
        Button { [menuActions, sid = session.id] in
            menuActions.send(.open(sid))
        } label: {
            SessionRow(
                session: session,
                // [T-ios-ipad-sidebar-running-indicator-stale] Running / suspended as
                // VALUES so a flip re-evaluates this row in place.
                isActive: isActive,
                isSuspended: isSuspended,
                highlightQuery: highlightQuery,
                matchSnippet: matchSnippet,
                topInset: SessionRowInsets.top(inFolder: inFolder),
                bottomInset: SessionRowInsets.bottom(inFolder: inFolder, isLast: isLastInFolder),
                unreadSource: unreadSource
            )
            // [T-ios-session-list-equatable-jank] Gate parent-driven re-eval on
            // SessionRow's cheap custom ==.
            .equatable()
        }
        .buttonStyle(SessionRowPressStyle(inFolder: inFolder, isLastInFolder: isLastInFolder))
        .background { FolderDropZone(role: dropRole) }  // [FIX-261103-10]
        // Entry D: long-press then move drags the session id; the system
        // arbitrates against .contextMenu on the same press.
        .draggable(session.id)
        .overlay {
            if isRegeneratingTitle {
                ZStack {
                    Color(.systemBackground).opacity(0.7)
                    ProgressView()
                }
            }
        }
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
        .listRowBackground(Group {
            if inFolder {
                FolderMemberRowBackground(isLast: isLastInFolder)
                    .overlay { if isDropTarget { FolderMemberRowDropTint(isLast: isLastInFolder) } }
            } else {
                Color(.systemBackground)
            }
        })
        .contextMenu {
            // [T-ios-crash-contextmenu-uaf] Value-only menu view, no closure captures.
            SessionContextMenu(
                key: MenuKey(sid: session.id, pinned: session.isPinned, title: session.title,
                             filed: session.isFiled, unread: isUnread,
                             autoFiled: session.isAutoFiled),
                actions: menuActions
            )
            .equatable()
        }
    }
}

/// iPad / Mac (`splitList`) row: selected through `List(selection:)` + `.tag`.
struct SessionSplitRow: View {
    let session: ChatSession
    let isHighlighted: Bool
    let isActive: Bool
    let isSuspended: Bool
    let highlightQuery: String?
    let matchSnippet: String?
    let isRegeneratingTitle: Bool
    /// The id the context menu acts on: the real id for a persisted draft row,
    /// nil for a never-sent draft (no menu). See [T-ios-ipad-new-session-contextmenu-broken].
    let menuSid: String?
    let inFolder: Bool
    let isLastInFolder: Bool
    /// [FIX-261103-10] A drag is over this row's folder: the member rows
    /// light up with the card, the same area that takes the drop.
    var isDropTarget = false
    /// [FEAT-261024-04] See SessionStackRow.
    var unreadSource: UnreadPartition.Source? = nil
    var isUnread = false
    /// [FEAT-261024-06] A mirror row's own tag ("unread:<sessionId>"); the
    /// List's selection binding maps it back to the chat.
    var rowTag: String? = nil
    let menuActions: SessionMenuActionChannel

    private static let highlightFill = Color(red: 183/255.0, green: 175/255.0, blue: 150/255.0).opacity(0.3)

    var body: some View {
        let _ = HomeListPerf.rowBuilt()
        SessionRow(
            session: session,
            isHighlighted: isHighlighted,
            isActive: isActive,
            isSuspended: isSuspended,
            highlightQuery: highlightQuery,
            matchSnippet: matchSnippet,
            topInset: SessionRowInsets.top(inFolder: inFolder),
            bottomInset: SessionRowInsets.bottom(inFolder: inFolder, isLast: isLastInFolder),
            unreadSource: unreadSource
        )
        .equatable()
        .background { FolderDropZone(role: dropRole) }  // [FIX-261103-10]
        .draggable(session.id)
        .overlay {
            if isRegeneratingTitle {
                ZStack {
                    Color(.systemBackground).opacity(0.7)
                    ProgressView()
                }
            }
        }
        // [T-ios-selected-session-contextmenu] On the row CONTENT, below the
        // selection layer, so it fires on the selected row too (GH#30).
        .contextMenu {
            if let menuSid {
                SessionContextMenu(
                    key: MenuKey(sid: menuSid, pinned: session.isPinned, title: session.title,
                                 filed: session.isFiled, unread: isUnread,
                             autoFiled: session.isAutoFiled),
                    actions: menuActions
                )
                .equatable()
            }
        }
        .tag(rowTag ?? session.id)
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
        .listRowBackground(
            ZStack {
                if inFolder {
                    FolderMemberRowBackground(isLast: isLastInFolder)
                        .overlay { if isDropTarget { FolderMemberRowDropTint(isLast: isLastInFolder) } }
                }
                // Flush selection band inside the group; the last member's
                // band takes the container's bottom radii.
                if isHighlighted {
                    SessionRowFill(inFolder: inFolder, isLastInFolder: isLastInFolder,
                                   color: Self.highlightFill)
                }
            }
        )
    }
}

/// [FIX-261103-10] A row's drop zone: part of its folder's card when it is a
/// member row, otherwise a catcher for whatever target is near.
extension SessionStackRow {
    var dropRole: FolderDropRole {
        if inFolder, let fid = session.folderId { return .member(folderId: fid) }
        return .catcher
    }
}

extension SessionSplitRow {
    var dropRole: FolderDropRole {
        if inFolder, let fid = session.folderId { return .member(folderId: fid) }
        return .catcher
    }
}

extension ChatSession {
    /// Stand-in for a row id that resolves to no session. Group ids come from
    /// `sessions` (plus the iPad draft, which sessionForRow resolves), so this
    /// should never render; it exists so a row is always exactly one view.
    /// HomeListPerf counts these as `nil` lookups.
    static func missingRowPlaceholder(_ id: String) -> ChatSession {
        ChatSession(id: id, title: nil, category: nil, modelId: "",
                    createdAt: .distantPast, updatedAt: .distantPast, lastMessage: nil)
    }
}

/// [PAR-261022-01] A row's space above and below the avatar (see
/// `SessionRow.topInset`): the avatar sits 10pt from its fill on the left,
/// top and bottom alike, loose or in a group card.
enum SessionRowInsets {
    static func top(inFolder: Bool) -> CGFloat { inFolder ? 10 : 12 }
    /// The last member's 4 extra is the card's bottom gutter
    /// (`FolderMemberRowBackground` ends 4pt above the row).
    static func bottom(inFolder: Bool, isLast: Bool) -> CGFloat {
        inFolder ? (isLast ? 14 : 10) : 12
    }
}

/// [T-nav-ghost-row-link] Press feedback for SessionStackRow's Button: the whole
/// row is the hit area and shows a fill while pressed, standing in for the cell
/// highlight the hidden NavigationLink used to get. A custom style also keeps
/// List from tinting the row's text with the accent colour.
///
/// [PAR-261022-01] The fill has the iPad selection's shape: a loose row's is a
/// rounded rect 6pt in from the sides and 2pt from top and bottom; a group
/// member's is a square band across the card's inner width, the last one
/// rounded by the card's bottom corners - not spilling into the gutters.
struct SessionRowPressStyle: ButtonStyle {
    var inFolder = false
    var isLastInFolder = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .background {
                if configuration.isPressed {
                    SessionRowFill(inFolder: inFolder, isLastInFolder: isLastInFolder,
                                   color: Color(.systemFill))
                }
            }
    }
}

/// [PAR-261022-01] A row's selection / press fill: see `SessionRowPressStyle`.
struct SessionRowFill: View {
    let inFolder: Bool
    let isLastInFolder: Bool
    let color: Color

    var body: some View {
        if inFolder {
            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: isLastInFolder ? 16 : 0,
                bottomTrailingRadius: isLastInFolder ? 16 : 0,
                topTrailingRadius: 0,
                style: .continuous
            )
            .fill(color)
            .padding(.horizontal, 6)
            .padding(.bottom, isLastInFolder ? 4 : 0)
        } else {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(color)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
        }
    }
}
