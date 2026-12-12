import Foundation

extension Notification.Name {
    static let newChatRequested = Notification.Name("newChatRequested")
    /// Posted when a new session is persisted to the database. `object` is the session ID (`String`).
    static let sessionDidCreate = Notification.Name("sessionDidCreate")
    /// Posted when a session's title or messages are updated.
    static let sessionDidUpdate = Notification.Name("sessionDidUpdate")
    /// [T-storage-session-cache] Posted after sessions were deleted outside
    /// the sidebar (Settings › Storage). userInfo: ["ids": [String]]. The
    /// sidebar drops the rows and closes the conversation if it was open.
    static let sessionsDeletedElsewhere = Notification.Name("sessionsDeletedElsewhere")
    /// Posted when an agent loop ends on a VM that is not the currently-displayed one.
    /// `object` is the session ID (`String`). Allows the active VM to reload from DB.
    static let sessionAgentLoopDidEnd = Notification.Name("sessionAgentLoopDidEnd")
    /// Posted when the user wants to move input (text + attachments) to another session.
    /// userInfo: ["targetId": String]
    static let moveInputToSession = Notification.Name("moveInputToSession")
    /// Posted when a session's model binding changes (group or direct entry).
    /// userInfo: ["sessionId": String] and optionally ["groupId": String] when bound to a group.
    static let sessionModelBindingChanged = Notification.Name("sessionModelBindingChanged")

    /// Posted by any path that's about to take over the screen (incoming
    /// share, WebApp deep-link launch). Every fullScreenCover host —
    /// AIChatView, the WindowGroup root — listens and dismisses its
    /// covers so the new content actually surfaces instead of getting
    /// stuck behind a leftover WebView / camera / gallery sheet.
    static let dismissAllImmersivePresentations = Notification.Name("dismissAllImmersivePresentations")
}

extension Notification.Name {
    static let thinkingBlockToggled = Notification.Name("thinkingBlockToggled")
    /// [T-fold-consecutive-tools] Posted by `ToolGroupRowView` on tap.
    /// `object` is the group's first folded block id (UUID); the message list
    /// flips that group's expanded state and re-lays it out.
    static let toolGroupToggled = Notification.Name("toolGroupToggled")
    /// Posted when a long-press selection menu's "Add to Chat Input" action
    /// fires. userInfo["text"] is the selected text to append. The active
    /// chat's AIChatView listens and forwards to `vm.appendToInputText`.
    static let chatInputAppendRequested = Notification.Name("chatInputAppendRequested")
    /// Posted when an inline media attachment (image / video thumbnail /
    /// audio waveform) finishes async loading and its intrinsic content
    /// size changes. The collection view listens and invalidates self-sizing
    /// caches so cells re-measure. notification.object is the source URL
    /// string (for logging only — handler invalidates all visible cells).
    /// [T-attachment-size-invalidate 2026-05-21]
    static let minisAttachmentSizeChanged = Notification.Name("minisAttachmentSizeChanged")
    /// Posted from a tool capsule's long-press menu "Re-run from here".
    /// userInfo["blockId"] is the AssistantBlock.id (UUID) of the tapped
    /// tool_use. The active AIChatView listens, maps the block to its
    /// owning assistant message, finds the preceding user message, and
    /// re-runs the agent loop from there. [T-ios-tool-bubble-longpress-menu]
    static let rerunFromToolBlock = Notification.Name("rerunFromToolBlock")
}

extension Notification.Name {
    /// Posted after a memory file (GLOBAL.md or daily log) is written
    /// locally — either by the user editing in MemoryManagementView, by
    /// memory_write tool, or by an inbound iCloud sync merge. Observers
    /// can use this to refresh their in-memory snapshot of memory files.
    static let memoryFilesDidChange = Notification.Name("com.openminis.app.memoryFilesDidChange")
}

extension Notification.Name {
    /// Posted by toggleUsage to tell the Coordinator to re-snapshot so the
    /// footer cell is inserted or removed on demand.
    static let messageListNeedsResnapshot = Notification.Name("messageListNeedsResnapshot")

    /// [T-ios-user-attach-mount-invalidate #182-followup] Posted by the send
    /// queue's drain when it mounts processed attachments onto an
    /// already-inserted user message (`chatMsg.attachments = attMetas`).
    /// `object` is the message's UUID.
    ///
    /// The mount is a +70pt-per-row in-place content change on a cell whose
    /// item identity does not move, so nothing on the normal invalidation path
    /// (reconfigure / prepareForReuse) runs. Device forensics (2026-08-08)
    /// showed the failure chain when the cell's
    /// FIRST real self-size lands inside the pre-mount window: the tile-less
    /// height (~68pt) enters `heightCache`, every later correct re-seed is
    /// rejected by `setPrecalcHeight`'s occupied-slot guard, and the
    /// width-matched cell cache + streaming-window short-circuit serve the
    /// stale height for the rest of the turn — the bubble truncates to one
    /// line with the tile seemingly detached above it. The Coordinator's
    /// handler breaks the chain with a TARGETED invalidation of that one cell.
    static let minisUserAttachmentsMounted = Notification.Name("minisUserAttachmentsMounted")
}

extension Notification.Name {
    /// Ask the on-screen chat to present the agent transcript page for a
    /// child session. userInfo: `childSessionId`, `title`, optional
    /// `parentSessionId`. Posted by the debug RPC and the insurance
    /// notification tap path.
    static let openHelperSheet = Notification.Name("openHelperSheet")
}
