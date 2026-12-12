//
//  ContentView+PendingShare.swift
//  Minis - home screen (session list, navigation, settings entry)
//
//  ContentView, share extension: picks up a share handed over by the share
//  extension (via ShareCoordinator) and opens a chat to receive it.
//
//  Map of the ContentView files: ContentView/ContentView.swift.
//

import SwiftUI

private let shareLog = AppLogger(category: "Share")

extension ContentView {
    // MARK: - Share Extension Handling

    func processPendingShare() {
        shareLog.info("[Share] processPendingShare called")

        // [T-share-vs-shortcut-state] An incoming share is the user's newest
        // explicit intent. If a Shortcuts / Home-Screen quick-action workflow
        // is still sitting in a non-idle state from an EARLIER launch (e.g.
        // `waitingForChatMount` stranded because the app was backgrounded
        // before the draft view mounted — that state has no timeout of its
        // own), it keeps steering navigation: its `ensuringHome` timeout or
        // `pendingDispatch` observer can fire `openSessionForPendingQuickAction`
        // and REPLACE the share's freshly opened session (and arm a stale
        // camera/voice cover on it) while the user is already typing. Clear
        // stale residue before the share takes over navigation. The 10s bar
        // leaves a genuinely in-flight workflow (cold quick-action launch
        // racing a persisted share record) untouched — that one still owns
        // its own checkpoints.
        QuickActionWorkflow.shared.resetIfStale(olderThan: 10, reason: "incoming share takeover")

        guard let pending = SharedContainerStore.loadPendingShare() else {
            // [T-share-double-raise] Reaching here with a buffer already staged
            // is the DUPLICATE pass, not a failure: the record was consumed and
            // cleared microseconds ago by the first pass. Say so explicitly —
            // the old "no data from extension" wording made a benign duplicate
            // look like the extension had written nothing.
            if shareCoordinator.pendingShareBuffer != nil {
                shareLog.info("[Share] processPendingShare: record already consumed, buffer staged (duplicate raise) — no-op")
            } else {
                shareLog.warning("[Share] loadPendingShare returned nil — no data from extension")
            }
            shareCoordinator.hasPendingShare = false
            return
        }

        shareLog.info("[Share] Loaded \(pending.items.count) items into buffer — launch flow unchanged")
        for (i, item) in pending.items.enumerated() {
            shareLog.info("[Share]   item[\(i)] kind=\(item.kind.rawValue) value=\(String(item.value.prefix(100)))")
        }

        SharedContainerStore.clearPendingShare()
        shareCoordinator.hasPendingShare = false
        shareCoordinator.storeBuffer(pending)
        // Navigation is NOT touched here. The normal launch screen logic runs independently.
        // AIChatView will consume the buffer when a new chat session is created (cached.isNew=true).
    }

    /// [FIX-261025-04] The chat on screen that an incoming share goes into,
    /// as the id its AIChatView answers to (ShareCoordinator.bufferTargets);
    /// nil when no chat is on screen, and a new session receives it.
    ///
    /// The share routing only asked the navigation stack - one column - so in
    /// two columns (iPad, iPhone Duo's inner screen), where the open chat is
    /// the detail column's `selectedSessionId` and the stack is always empty,
    /// every share opened a new session instead of landing in the chat the
    /// user had open. A remote chat's route id ("remote:<device>:<session>")
    /// is reduced to the session id its view reports, or the share would be
    /// addressed to no view and expire.
    var foregroundShareTarget: String? {
        let onScreen: String? = isWideLayout
            ? selectedSessionId
            : (navigationPath.isEmpty ? nil : currentStackSessionId)
        guard let id = onScreen else { return nil }
        return Self.shareTargetId(forRouteId: id)
    }

    /// [FIX-261025-04] "remote:<device>:<session>" -> "<session>"; any other
    /// id (a session, a "__new__" draft) as it is.
    static func shareTargetId(forRouteId id: String) -> String {
        guard id.hasPrefix("remote:") else { return id }
        let parts = id.split(separator: ":", maxSplits: 2)
        return parts.count == 3 ? String(parts[2]) : id
    }
}
