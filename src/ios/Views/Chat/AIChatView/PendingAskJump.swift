//
//  PendingAskJump.swift
//  Minis - chat page (AIChatView)
//
//  [FEAT-261030-09] "Questions waiting" button: the chat's user_ask cards
//  still waiting for an answer, counted, and a tap that walks to them -
//  nearest to the viewport first, then each earlier one, wrapping from the
//  oldest to the newest. Rules: `PendingAskJump` (pure, standalone-tested);
//  the scroll: MessageListV3Coordinator+PendingAsk.swift.
//
//  Map of the AIChatView files: AIChatView/AIChatView.swift.
//

import SwiftUI

// BEGIN PendingAskJump
/// Where the next tap on the "questions waiting" button goes.
///
/// - Only pending cards count (not answered, timed out, closed or replaced);
///   a multi-question ask is one card.
/// - First tap: the nearest card ABOVE the viewport's top; with none above,
///   the nearest one at or below it.
/// - Each further tap: the card before the last one jumped to; from the
///   oldest it wraps to the newest.
/// - The cursor follows an ask, not a slot: a new ask arriving later in the
///   chat does not move it; the card it points at being answered leaves the
///   cursor on that card's place, so the next tap goes to the card before
///   it (or wraps). No card left, or another chat: no cursor.
enum PendingAskJump {
    struct Card: Equatable {
        /// The ask's requestId.
        var id: String
        /// The card's item index in the list (grows with time).
        var position: Int
    }

    struct Cursor: Equatable {
        var sessionId: String
        /// The card last jumped to, and where it was.
        var id: String
        var position: Int
    }

    /// - Parameters:
    ///   - cards: the chat's pending cards found in the list, oldest first.
    ///   - viewportTop: the item index at the top of the viewport.
    static func next(cards: [Card], viewportTop: Int, cursor: Cursor?, sessionId: String) -> Card? {
        guard !cards.isEmpty else { return nil }
        let cards = cards.sorted { $0.position < $1.position }
        if let cursor, cursor.sessionId == sessionId {
            if let i = cards.firstIndex(where: { $0.id == cursor.id }) {
                return i > 0 ? cards[i - 1] : cards[cards.count - 1]
            }
            // Its card was answered meanwhile: on from where it was.
            return cards.last(where: { $0.position < cursor.position }) ?? cards[cards.count - 1]
        }
        return cards.last(where: { $0.position < viewportTop })
            ?? cards.first(where: { $0.position >= viewportTop })
    }

    /// The cursor as it stands against the pending asks now (oldest first):
    /// kept while it points at a pending ask of this chat, else none.
    static func validCursor(_ cursor: Cursor?, pendingIds: [String], sessionId: String) -> Cursor? {
        guard let cursor, cursor.sessionId == sessionId, pendingIds.contains(cursor.id) else { return nil }
        return cursor
    }

    /// "2/3": which card the cursor is on, by age (1 = oldest), of how many.
    /// nil when the cursor points at none of them.
    static func ordinal(of id: String?, pendingIds: [String]) -> (index: Int, count: Int)? {
        guard let id, let i = pendingIds.firstIndex(of: id) else { return nil }
        return (i + 1, pendingIds.count)
    }

    // MARK: - [FIX-261030-19] Which pending asks have a card in the list

    /// A message as the lookup sees it: its assistant blocks' tool-use ids.
    struct MessageShape {
        var id: UUID
        var isAssistant: Bool
        var blocks: [(id: UUID, toolUseId: String?)]
    }

    /// A list item, reduced to what the lookup needs.
    enum ItemRef: Hashable {
        /// The card's own row: `.assistantBlock(messageId, blockId)`.
        case block(message: UUID, block: UUID)
        /// The message's first row of any kind (the fallback).
        case message(UUID)
    }

    enum Lookup: Equatable {
        /// `exact`: the card's own row; otherwise its message's first row.
        case found(index: Int, exact: Bool)
        /// No assistant message carries the toolCallId: deleted, rolled back,
        /// compacted, retried, a recovered ask whose message is not there,
        /// or not loaded yet.
        case noMessage
        /// The message is there but has no row in the list.
        case noItem
    }

    /// Where an ask's card is, by its toolCallId. A user_ask block is never
    /// folded (ToolFoldPlanner), so its row is `.block(message, block)`.
    /// ONE lookup for both the button's count and the jump, so the number
    /// shown is always the number of cards a tap can reach.
    static func locate(toolCallId: String, messages: [MessageShape],
                       itemIndex: (ItemRef) -> Int?) -> Lookup {
        guard let message = messages.first(where: { m in m.isAssistant && m.blocks.contains { $0.toolUseId == toolCallId } }),
              let block = message.blocks.first(where: { $0.toolUseId == toolCallId }) else { return .noMessage }
        if let i = itemIndex(.block(message: message.id, block: block.id)) { return .found(index: i, exact: true) }
        if let i = itemIndex(.message(message.id)) { return .found(index: i, exact: false) }
        return .noItem
    }

    /// The pending asks (oldest first, as (requestId, toolCallId)) split into
    /// the cards the list can reach and the orphans it cannot; `fallbacks`
    /// are the cards reached through their message's first row.
    static func reachable(pending: [(id: String, toolCallId: String)], messages: [MessageShape],
                          itemIndex: (ItemRef) -> Int?)
        -> (cards: [Card], orphans: [(id: String, lookup: Lookup)], fallbacks: Set<String>) {
        var cards: [Card] = []
        var orphans: [(id: String, lookup: Lookup)] = []
        var fallbacks: Set<String> = []
        for ask in pending {
            let lookup = locate(toolCallId: ask.toolCallId, messages: messages, itemIndex: itemIndex)
            guard case .found(let i, let exact) = lookup else {
                orphans.append((ask.id, lookup))
                continue
            }
            cards.append(.init(id: ask.id, position: i))
            if !exact { fallbacks.insert(ask.id) }
        }
        return (cards, orphans, fallbacks)
    }

    /// The asks the button counts: pending now AND found in the list at the
    /// last check. `reachable` nil: the list has not been checked yet for
    /// this chat (loading, just switched) - show nothing rather than a count
    /// that would drop to 0 and come back. An answer drops out at once
    /// (pending changes first); a new ask counts once its card is found.
    static func counted(pending: [String], reachable: [String]?) -> [String] {
        guard let reachable else { return [] }
        let found = Set(reachable)
        return pending.filter { found.contains($0) }
    }
}
// END PendingAskJump

/// [FIX-261030-19] Per chat, the pending asks whose card the message list
/// found at its last check (PendingAskJump.reachable), oldest first. Written
/// by the list (MessageListV3Coordinator+PendingAsk) only once it is ready,
/// so a chat still loading keeps its last value instead of flashing 0.
///
/// This is the button's count only. The sidebar badge (UserAskPendingIndex)
/// and the in-app banner keep counting every pending ask of a chat, card or
/// not: they say "an agent in this chat is waiting for you", which is true
/// with the transcript unloaded; the button says "tap to reach a card", which
/// is only true for a card in the list.
@MainActor
final class PendingAskReachability: ObservableObject {
    static let shared = PendingAskReachability()
    @Published private(set) var reachable: [String: [String]] = [:]

    func set(_ ids: [String], for sessionId: String) {
        if reachable[sessionId] != ids { reachable[sessionId] = ids }
    }
}

extension Notification.Name {
    /// [FEAT-261030-09] The "questions waiting" button was tapped. userInfo:
    /// `sessionId`. The chat's message list jumps to the next card.
    static let jumpToPendingAsk = Notification.Name("jumpToPendingAsk")
    /// [FEAT-261030-09] The list jumped to a card. userInfo: `sessionId`,
    /// `requestId`. The button shows which one ("2/3").
    static let pendingAskJumped = Notification.Name("pendingAskJumped")
}

/// The chat's pending asks, oldest first: the source the badge, the in-app
/// banner and this button share (UserAskCenter.asks).
@MainActor
enum PendingAskSource {
    static func pending(inSession sessionId: String?, now: Date = Date()) -> [PendingAsk] {
        guard let sessionId else { return [] }
        return UserAskCenter.shared.asks.values
            .filter { $0.sessionId == sessionId && $0.state == .pending && !$0.isExpired(at: now) }
            .sorted { $0.createdAt != $1.createdAt ? $0.createdAt < $1.createdAt : $0.requestId < $1.requestId }
    }
}

/// [FEAT-261030-09] The floating button: the user_ask glyph and the count,
/// "2/3" once a tap has landed on a card. Hidden with nothing pending.
struct PendingAskJumpButton: View {
    let sessionId: String?
    @ObservedObject private var center = UserAskCenter.shared
    @ObservedObject private var reachability = PendingAskReachability.shared
    @State private var current: String?

    /// [FIX-261030-19] Pending asks whose card the list can reach - the
    /// jump's own lookup - not every pending ask: a count of 2 with no card
    /// to go to was a button that did nothing.
    private var pendingIds: [String] {
        PendingAskJump.counted(pending: PendingAskSource.pending(inSession: sessionId).map(\.requestId),
                               reachable: sessionId.flatMap { reachability.reachable[$0] })
    }

    var body: some View {
        let ids = pendingIds
        Group {
            if !ids.isEmpty {
                let ordinal = PendingAskJump.ordinal(of: current, pendingIds: ids)
                Button {
                    guard let sessionId else { return }
                    NotificationCenter.default.post(name: .jumpToPendingAsk, object: nil, userInfo: ["sessionId": sessionId])
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: UserAskPendingIndex.glyph)
                            .font(.system(size: 13, weight: .semibold))
                        Text(verbatim: ordinal.map { "\($0.index)/\($0.count)" } ?? "\(ids.count)")
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    }
                    .foregroundStyle(FloatingCircleButtonSurface.glyphStyle)
                    .padding(.horizontal, 10)
                    .frame(minWidth: 36, minHeight: 36)
                    .modifier(FloatingCapsuleButtonSurface())
                }
                .accessibilityLabel(String(format: AppLocalized("%lld questions waiting"), Int64(ids.count)))
                .accessibilityValue(ordinal.map { String(format: AppLocalized("%lld of %lld"), Int64($0.index), Int64($0.count)) } ?? "")
                .accessibilityHint(AppLocalized("Shows the next earlier question"))
                .transition(.opacity.combined(with: .scale(scale: 0.8)))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: ids.isEmpty)
        .onChange(of: ids) { ids in
            // Answered meanwhile: no "k/N" for a card that is gone.
            if let c = current, !ids.contains(c) { current = nil }
        }
        .onChange(of: sessionId) { _ in current = nil }
        .onReceive(NotificationCenter.default.publisher(for: .pendingAskJumped)) { note in
            guard let info = note.userInfo, info["sessionId"] as? String == sessionId else { return }
            current = info["requestId"] as? String
        }
    }
}

/// The circle buttons' surface (FloatingCircleButtonSurface: glass on
/// iOS 26, an opaque disc before), as a capsule that grows with "2/3".
private struct FloatingCapsuleButtonSurface: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular.interactive(), in: .capsule)
                .contentShape(Capsule())
        } else {
            content
                .background {
                    Color(.systemBackground)
                        .opacity(colorScheme == .dark ? 0.8 : 0.92)
                        .clipShape(Capsule())
                }
                .overlay(Capsule().stroke(Color.gray.opacity(0.35), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
                .contentShape(Capsule())
        }
    }
}

/// [FEAT-261030-09] The same entry in iPhone Duo's vertical bar.
struct PendingAskBarItem: View {
    let sessionId: String?
    @ObservedObject private var center = UserAskCenter.shared
    @ObservedObject private var reachability = PendingAskReachability.shared

    var body: some View {
        // [FIX-261030-19] The same count as the floating button.
        let count = PendingAskJump.counted(pending: PendingAskSource.pending(inSession: sessionId).map(\.requestId),
                                           reachable: sessionId.flatMap { reachability.reachable[$0] }).count
        if count > 0, let sessionId {
            Button {
                NotificationCenter.default.post(name: .jumpToPendingAsk, object: nil, userInfo: ["sessionId": sessionId])
            } label: {
                Label {
                    Text(AppLocalized("Questions Waiting")) + Text(verbatim: " · \(count)")
                } icon: {
                    Image(systemName: UserAskPendingIndex.glyph)
                }
            }
            .accessibilityLabel(String(format: AppLocalized("%lld questions waiting"), Int64(count)))
        }
    }
}

/// [FEAT-261030-09] Where the button sits: in the column of the floating
/// scroll buttons (same trailing padding and content width), on the
/// scheduled-task capsule's row under the navigation bar - right of the
/// capsule, which is centred and hugs its content. Without the capsule it
/// sits just under the top banners (search bar, error, notice), never on
/// them. Far from the bottom scroll and download buttons, so the three never
/// overlap, and protected from the read-replies capsule like them.
struct PendingAskJumpSlot: View {
    let sessionId: String?
    /// The top banners' height (AIChatView.topBannersHeight).
    let bannersHeight: CGFloat
    let maxContentWidth: CGFloat?
    @ObservedObject private var registry = AgentJobRegistry.shared
    @ObservedObject private var dismissals = ScheduledBannerDismissals.shared

    /// ScheduledTaskBanner's own condition for showing the capsule.
    private var capsuleShown: Bool {
        guard let sessionId else { return false }
        let ids = registry.activeScheduleJobIdsBySession[sessionId] ?? []
        return !ids.isEmpty && !dismissals.isDismissed(ids, in: sessionId)
    }

    var body: some View {
        PendingAskJumpButton(sessionId: sessionId)
            // [FEAT-261108-03 G6] Its own frame for the floating bubble.
            .floatingBubbleObstacle("pendingAskButton")
            .padding(.trailing, 4)
            .frame(maxWidth: maxContentWidth ?? .infinity, alignment: .trailing)
            .padding(.horizontal, 12)
            // The capsule's row starts 6 pt down (ScheduledTaskBanner.card).
            .padding(.top, capsuleShown ? 6 : bannersHeight + 6)
            .frame(maxWidth: .infinity, alignment: .top)
            .animation(.easeInOut(duration: 0.2), value: capsuleShown)
            .capsuleProtectedFrame("pendingAskButton")
    }
}
