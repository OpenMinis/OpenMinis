//
//  MessageListV3Coordinator+PendingAsk.swift
//  Minis - V3 chat message list (Agent/MessageList/CollectionViewMessageListV3)
//
//  [FEAT-261030-09] The "questions waiting" button's jump: to the user_ask
//  card nearest the viewport, then each earlier one (PendingAskJump). Built
//  like scrollToPreviousUserTurn (visible items -> item identifiers ->
//  scrollToItem) but with its own cursor, so the turn walk's
//  lastJumpedUserId is never touched. A browse action: auto-scroll is left,
//  never turned on - from the bottom (auto-scrolling, where this button can
//  be tapped, unlike the turn walk's) it takes the transition a drag makes,
//  as the in-chat search's jump does, so neither the bottom pin nor
//  streaming pulls the list back down.
//
//  Seam: one `extension CollectionViewMessageListV3.Coordinator`, 8-space
//  members as in the other +files. Stored state: `pendingAskCursor` in
//  MessageListV3Coordinator.swift.
//

import UIKit

extension CollectionViewMessageListV3.Coordinator {

        /// [FIX-261030-19] The chat's pending asks split into cards the list
        /// can reach and orphans, through PendingAskJump.reachable - the one
        /// lookup behind both the button's count and the jump. nil: the list
        /// is not ready for this chat (no view / data source, still loading,
        /// another chat's model) - nothing to say yet.
        func pendingAskCards(sessionId: String) -> (cards: [PendingAskJump.Card], pending: Int)? {
            guard viewController?.collectionView != nil, let vm, let ds = dataSource,
                  vm.sessionId == sessionId, !vm.isLoadingSession else { return nil }
            let pending = PendingAskSource.pending(inSession: sessionId)
            let shapes = vm.messages.map { m in
                PendingAskJump.MessageShape(id: m.id, isAssistant: m.role == .assistant,
                                            blocks: m.role == .assistant ? m.blocks.map { ($0.id, $0.toolUseId) } : [])
            }
            var index: [PendingAskJump.ItemRef: Int] = [:]
            for (i, item) in ds.snapshot().itemIdentifiers.enumerated() {
                if case .assistantBlock(let mid, let bid) = item { index[.block(message: mid, block: bid)] = i }
                if index[.message(item.messageId)] == nil { index[.message(item.messageId)] = i }
            }
            let result = PendingAskJump.reachable(pending: pending.map { ($0.requestId, $0.toolCallId) },
                                                  messages: shapes, itemIndex: { index[$0] })
            let log = AppLogger(category: "ScrollDiag")
            let toolCallIds = Dictionary(pending.map { ($0.requestId, $0.toolCallId) }, uniquingKeysWith: { a, _ in a })
            var orphansNow: Set<String> = []
            for orphan in result.orphans {
                orphansNow.insert(orphan.id)
                // Once per ask while it stays an orphan, not on every check.
                guard !loggedPendingAskOrphans.contains(orphan.id) else { continue }
                let why = orphan.lookup == .noItem ? "message has no row in the list" : "no assistant message carries it"
                log.info("[ScrollDiag][pendingAsk][ORPHAN] req=\(orphan.id.prefix(8)) tool=\((toolCallIds[orphan.id] ?? "").prefix(16)) sid=\(sessionId.prefix(8)) - \(why); not counted, not reachable")
            }
            loggedPendingAskOrphans = orphansNow
            for card in result.cards where result.fallbacks.contains(card.id) {
                log.info("[ScrollDiag][pendingAsk] req=\(card.id.prefix(8)) card row not in the list - its message's row \(card.position) stands in")
            }
            return (result.cards, pending.count)
        }

        /// [FIX-261030-19] Re-checks which pending asks the list can reach and
        /// hands that to the button (PendingAskReachability). Not ready: the
        /// button keeps the last value. Coalesced: asks, messages and loads
        /// arrive in bursts, and the snapshot applies a turn after messages.
        func schedulePendingAskReachability() {
            pendingAskReachabilityWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, let sid = self.vm?.sessionId,
                      let found = self.pendingAskCards(sessionId: sid) else { return }
                PendingAskReachability.shared.set(found.cards.sorted { $0.position < $1.position }.map(\.id), for: sid)
            }
            pendingAskReachabilityWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        }

        func scrollToPendingAsk(sessionId: String, animated: Bool = true) {
            let log = AppLogger(category: "ScrollDiag")
            guard let cv = viewController?.collectionView else {
                log.info("[ScrollDiag][pendingAsk] ABORT list not ready")
                return
            }
            // Another chat's cursor is dropped. One whose card was answered
            // meanwhile is kept: PendingAskJump goes on from its place.
            if pendingAskCursor?.sessionId != sessionId { pendingAskCursor = nil }
            guard let found = pendingAskCards(sessionId: sessionId) else {
                log.info("[ScrollDiag][pendingAsk] ABORT list not ready for this chat (loading)")
                return
            }
            let cards = found.cards
            // The tap's own check is the freshest: the count follows it.
            PendingAskReachability.shared.set(cards.sorted { $0.position < $1.position }.map(\.id), for: sessionId)
            let top = cv.indexPathsForVisibleItems.min()?.item ?? 0
            guard let target = PendingAskJump.next(cards: cards, viewportTop: top, cursor: pendingAskCursor,
                                                   sessionId: sessionId) else {
                log.info("[ScrollDiag][pendingAsk] ABORT pending=\(found.pending) none reachable in the list")
                pendingAskCursor = nil
                return
            }
            pendingAskCursor = .init(sessionId: sessionId, id: target.id, position: target.position)
            let ip = IndexPath(item: target.position, section: 0)
            guard ip.item < cv.numberOfItems(inSection: 0) else { return }
            if scrollMode == .autoScrolling { scrollMode = .userBrowsing }
            clampAfterSessionLoad = false
            log.info("[ScrollDiag][pendingAsk][CALL] target=\(target.id.prefix(8)) item=\(target.position) viewportTop=\(top) cards=\(cards.map(\.position)) \(Self.nbDump(cv))")
            // The long move on the list's own path (scrollToItem, as the turn
            // walk): it measures what it passes. Then, settled, the card is
            // nudged down below the button.
            cv.scrollToItem(at: ip, at: .top, animated: animated)
            NotificationCenter.default.post(name: .pendingAskJumped, object: nil,
                                            userInfo: ["sessionId": sessionId, "requestId": target.id])
            DispatchQueue.main.async { [weak self] in self?.syncScrollFlags() }
            // A card far off screen was placed by an estimated height; once
            // it is measured the first landing can be off. Land again on it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                guard let self, let cv = self.viewController?.collectionView,
                      self.pendingAskCursor?.id == target.id,
                      ip.item < cv.numberOfItems(inSection: 0),
                      !cv.isTracking, !cv.isDecelerating else { return }
                cv.scrollToItem(at: ip, at: .top, animated: false)
                cv.layoutIfNeeded()
                if let y = self.landingOffset(cv, at: ip) {
                    cv.setContentOffset(CGPoint(x: cv.contentOffset.x, y: y), animated: false)
                }
                self.syncScrollFlags()
            }
        }

        /// The card's top lands this far below the list's top, clear of the
        /// button that sits there (36 pt + its 6 pt margins).
        static let pendingAskLandingGap: CGFloat = 48

        func landingOffset(_ cv: UICollectionView, at ip: IndexPath) -> CGFloat? {
            guard let attrs = cv.layoutAttributesForItem(at: ip) else { return nil }
            let minY = -cv.adjustedContentInset.top
            let maxY = max(minY, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
            return min(max(attrs.frame.minY - cv.adjustedContentInset.top - Self.pendingAskLandingGap, minY), maxY)
        }

}
