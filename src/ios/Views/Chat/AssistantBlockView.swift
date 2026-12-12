import SwiftUI
import Combine

// MARK: - Assistant Block View (individual block — isolated invalidation)

struct AssistantBlockView: View {
    @ObservedObject var block: AssistantBlock
    @ObservedObject var message: ChatMessage
    let isActiveMessage: Bool
    var commandStartTime: Date?
    var onStop: (() -> Void)?
    var onTapBlank: ((CGPoint) -> Void)?
    /// [#414] Asked at tap time whether this block is the text block the usage
    /// capsule sits under; when set, blank taps only count in its last lines.
    var blankTapEligible: (() -> Bool)? = nil
    var onShareMessages: (() -> Void)?
    /// [T-selection-menu-minis-tts] Selection-menu read-aloud hooks, plumbed
    /// down to SelectableMarkdownView (nil for non-text or streaming contexts).
    var onReadAloud: (() -> Void)?
    var onSpeakText: ((String) -> Void)?
    var browserPool: BrowserTabPool?
    var toolSnapshots: [ToolSnapshotItem] = []
    @Binding var highlightedBlockId: UUID?
    @Binding var detailBlock: AssistantBlock?
    private var isHighlighted: Bool { highlightedBlockId == block.id }

    var body: some View {
        switch block.kind {
        case .text:
            // [FIX-261107-17] Not drawn when it would show nothing ("[]()").
            if !AssistantTextVisibility.rendersNothing(block.content) {
                textBlockView
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(ChatColors.accent.opacity(isHighlighted ? 0.10 : 0))
                    )
            }
        case .thinking:
            ThinkingBlockView(
                block: block,
                isStreaming: isActiveMessage && message.blocks.last?.id == block.id
            )
            .padding(.vertical, 2)
        case .shellTool:
            ToolCapsuleView(block: block, icon: "terminal", accentColor: .green,
                            commandStartTime: commandStartTime, onStop: onStop, browserPool: browserPool,
                            toolSnapshots: toolSnapshots, detailBlock: $detailBlock)
        case .fileReadTool:
            ToolCapsuleView(block: block, icon: "doc.text", accentColor: .cyan,
                            commandStartTime: commandStartTime, onStop: onStop,
                            toolSnapshots: toolSnapshots, detailBlock: $detailBlock)
        case .fileWriteTool:
            ToolCapsuleView(block: block, icon: "doc.text.fill", accentColor: .blue,
                            commandStartTime: commandStartTime, onStop: onStop,
                            toolSnapshots: toolSnapshots, detailBlock: $detailBlock)
        case .fileEditTool:
            ToolCapsuleView(block: block, icon: "square.and.pencil", accentColor: .orange,
                            commandStartTime: commandStartTime, onStop: onStop,
                            toolSnapshots: toolSnapshots, detailBlock: $detailBlock)
        case .browserTool:
            ToolCapsuleView(block: block, icon: "globe", accentColor: .blue,
                            commandStartTime: commandStartTime, onStop: onStop, browserPool: browserPool,
                            toolSnapshots: toolSnapshots, detailBlock: $detailBlock)
        case .readImageTool:
            ToolCapsuleView(block: block, icon: "photo", accentColor: .purple,
                            commandStartTime: commandStartTime, onStop: onStop,
                            toolSnapshots: toolSnapshots, detailBlock: $detailBlock)
        case .memoryTool:
            ToolCapsuleView(block: block, icon: "brain.head.profile", accentColor: .pink,
                            commandStartTime: commandStartTime, onStop: onStop,
                            toolSnapshots: toolSnapshots, detailBlock: $detailBlock)
        case .userAskTool:
            // [T-user-ask] The interactive question card.
            UserAskCardView(block: block)
        case .delegateTool:
            if HelperBlockInfo.controlSummary(block) != nil {
                // [T-subagent-control-capsule] A status / steer / cancel /
                // resume call is the model operating on its own sub agents —
                // a tool call like any other, so it gets the ordinary tool
                // capsule rather than a bespoke row.
                //
                // The first cut was a centred grey line. It read as a section
                // divider rather than an action, said nothing about WHAT was
                // sent, could not be opened, and its own vertical padding made
                // it taller than the capsules around it. The shared capsule
                // fixes all four at once: same metrics as every other tool, a
                // tappable detail sheet carrying the full arguments and result,
                // and the sub agent accent so it still reads as agent work.
                ToolCapsuleView(block: block, icon: "slider.horizontal.3",
                                accentColor: HelperAccent.color,
                                commandStartTime: commandStartTime, onStop: onStop,
                                toolSnapshots: toolSnapshots, detailBlock: $detailBlock)
            } else {
                // [T-p2-helper-block-render] Own view: status / tier / elapsed /
                // summary instead of the generic capsule's raw content.
                HelperBlockView(block: block, detailBlock: $detailBlock)
            }
        case .info:
            // Reason lines (⚠️, the middle elided past nine) then the final
            // switched line. [T-in-chat-search] Shared with the search, which
            // must see exactly these lines.
            let lines = ChatSearchDisplayText.infoLines(block.content)
            let displayReasons = lines.reasons
            let switchedLine = lines.switched
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(displayReasons.enumerated()), id: \.offset) { i, line in
                    SearchHighlightText(line, blockId: block.id, field: .line(i), messageId: message.id)
                        .font(.system(size: 10))
                        .foregroundStyle(ChatColors.primaryText.opacity(0.45))
                        .lineLimit(2)
                }
                if let switchedLine {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.orange.opacity(0.8))
                        SearchHighlightText(switchedLine, blockId: block.id, field: .title, messageId: message.id)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(ChatColors.primaryText.opacity(0.75))
                            .lineLimit(2)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.orange.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.14), lineWidth: 0.5))
            .contextMenu {
                Button {
                    UIPasteboard.general.string = block.content
                } label: {
                    Label(AppLocalized("Copy Error"), systemImage: "doc.on.doc")
                }
            }
        }
    }

    @ViewBuilder
    private var textBlockView: some View {
        SelectableMarkdownView(
            markdown: block.content,
            cachedContent: block.cachedMarkdown,
            cachedAttributedString: block.cachedAttributedString,
            messageId: message.id,
            blockId: block.id,
            onTapBlank: onTapBlank,
            blankTapEligible: blankTapEligible,
            onShareMessages: onShareMessages,
            onReadAloud: onReadAloud,
            onSpeakText: onSpeakText,
            // [FIX-261029-12] A long reply is several text blocks; "Copy Full
            // Reply" reads them all when it is picked.
            fullReplyBlocks: { [message] in
                message.blocks.map {
                    if case .text = $0.kind { return FullReplyCopy.Block(id: $0.id, isText: true, content: $0.content) }
                    return FullReplyCopy.Block(id: $0.id, isText: false, content: "")
                }
            }
        )
        .fixedSize(horizontal: false, vertical: true)
        .modifier(MinisOpenURLHandler())
    }
}

// MARK: - Shimmer Overlay (continuous diagonal shine via offset animation)

/// A diagonal shimmer band that sweeps from top-leading to bottom-trailing.
/// Uses a single stable gradient with an animated offset rather than rebuilding
/// gradient stops every frame — avoids a CAGradientLayer colorspace teardown
/// race during CATransaction flush (EXC_BAD_ACCESS at encode_colorspace).
struct ShimmerOverlay: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var offsetX: CGFloat = -1.0

    private var peakOpacity: CGFloat {
        colorScheme == .light ? 0.75 : 0.25
    }

    private func bell(_ x: CGFloat) -> CGFloat {
        exp(-4.5 * x * x)
    }

    private var stableStops: [Gradient.Stop] {
        let stepCount = 12
        let bandRadius: CGFloat = 0.40
        let center: CGFloat = 0.5
        var stops: [Gradient.Stop] = []
        stops.append(.init(color: .white.opacity(0), location: 0))
        for i in 0...stepCount {
            let frac = CGFloat(i) / CGFloat(stepCount)
            let pos = center - bandRadius + frac * bandRadius * 2.0
            let dist = (pos - center) / bandRadius
            let alpha = bell(dist) * peakOpacity
            stops.append(.init(color: .white.opacity(Double(alpha)), location: pos))
        }
        stops.append(.init(color: .white.opacity(0), location: 1))
        return stops
    }

    var body: some View {
        GeometryReader { geo in
            let diag = geo.size.width + geo.size.height
            Rectangle()
                .fill(
                    LinearGradient(
                        stops: stableStops,
                        startPoint: UnitPoint(x: 0, y: 1),
                        endPoint: UnitPoint(x: 1, y: 0)
                    )
                )
                .frame(width: diag, height: geo.size.height)
                .offset(x: offsetX * geo.size.width)
                .onAppear {
                    withAnimation(
                        .linear(duration: 2.8)
                        .repeatForever(autoreverses: false)
                    ) {
                        offsetX = 1.0
                    }
                }
        }
        .clipped()
    }
}

// MARK: - Tool Capsule View (unified pill for all tool types)

struct ToolCapsuleView: View {
    @ObservedObject var block: AssistantBlock
    let icon: String
    let accentColor: Color
    var commandStartTime: Date?
    var onStop: (() -> Void)?
    var browserPool: BrowserTabPool?
    var toolSnapshots: [ToolSnapshotItem] = []
    @Binding var detailBlock: AssistantBlock?
    @State private var dotsActive = false
    /// [T-tool-bg-suspended-hint] Drives the background-suspension info alert.
    @State private var showBgHintAlert = false
    /// [T-ios-memory-write-revoke] Confirmation + result alerts for undoing a
    /// memory_write straight from the tool capsule's long-press menu.
    @State private var showRevokeMemoryAlert = false
    @State private var revokeMemoryResult: String?
    @State private var showRevokeMemoryResultAlert = false
    @ObservedObject private var keepAlive = BackgroundKeepAliveManager.shared

    /// Show the yellow ⓘ hint only when this tool was flagged as background-
    /// suspended AND enhanced background isn't already effective (nothing to
    /// suggest if it's on). Mirrors the BackgroundInterruptionTracker gate.
    private var showBgSuspendedHint: Bool {
        block.wasBackgroundSuspended && !keepAlive.enhancedBackgroundEffective
    }
    /// [T-bka-continued-hint] The ⓘ is about a slow continued-task period,
    /// not a suspension (read when the published flag re-renders the view).
    private var bgHintRanSlowly: Bool {
        ContinuedRunHintStore.blockIds.contains(block.id)
    }
    /// [T-ios-retry-hide-when-processing] Used to suppress the "Re-run From
    /// Here" long-press menu item while the agent loop is busy — tapping it
    /// mid-run would corrupt the in-flight processing state.
    @EnvironmentObject private var vm: AIChatViewModel

    /// [T-ios-memory-write-revoke] Whether this block is a `memory_write` that
    /// carries input args at all — the cheap check that decides whether the Undo
    /// menu item is offered. Deliberately does NOT parse the JSON: this feeds
    /// `ToolMenuKey`, which is rebuilt on every eager body pass, and re-running
    /// `JSONSerialization` there is exactly the per-frame work the menu gate
    /// exists to avoid. Other tools and `memory_get` never match.
    private var isRevocableMemoryWrite: Bool {
        guard case .memoryTool(let action) = block.kind, action == "memory_write" else { return false }
        guard let args = block.toolInputArgs else { return false }
        return !args.isEmpty
    }

    /// The text this block wrote to memory. Parsed lazily — only when the menu
    /// item is actually tapped — same treatment as `toolDetailsClipboard`.
    /// Nil when the args carry no non-empty `content` (e.g. a malformed or
    /// still-streaming tool call), which the confirm action treats as a no-op.
    private var memoryWriteContent: String? {
        guard case .memoryTool(let action) = block.kind, action == "memory_write" else { return nil }
        return MemoryWriteRevoker.writtenContent(fromToolInputArgs: block.toolInputArgs)
    }

    /// Display text: prefer LLM-generated toolSummary, fall back to toolDescription.
    /// [T-subagent-control-capsule] A control call describes itself from the
    /// action it performed ("Resumed 2 sub agent(s)"), which is the whole
    /// point of the row. Its `tool_title` names the RUN it acted on, so
    /// preferring the summary here would label three different operations
    /// on the same sub agent identically.
    /// [T-in-chat-search] Defined once in ChatSearchDisplayText, which the
    /// search reads too.
    private var displayText: String {
        ChatSearchDisplayText.toolCapsule(block)
    }

    /// [T-in-chat-search] The message this capsule belongs to (set by the
    /// list cell), so its line can carry search highlights.
    @Environment(\.chatSearchMessageId) private var searchMessageId
    @Environment(\.chatSearchHighlights) private var searchHighlights

    /// [T-ios-tool-bubble-longpress-menu] Human-readable, paste-back-able
    /// dump of this tool call + its result for the "Copy Tool Details"
    /// menu action. Pulls tool name from the block kind, the input JSON
    /// from toolInputArgs (pretty-printed when it parses), and the result
    /// text + status from the block's content / toolStatus (with the
    /// snapshot text as a fallback source).
    private var toolDetailsClipboard: String {
        // Tool name from the block kind.
        let toolName: String
        switch block.kind {
        case .shellTool:     toolName = "shell_execute"
        case .fileReadTool:  toolName = "file_read"
        case .fileWriteTool: toolName = "file_write"
        case .fileEditTool:  toolName = "file_edit"
        case .browserTool:   toolName = "browser_use"
        case .readImageTool: toolName = "read_image"
        case .memoryTool:    toolName = "memory"
        case .delegateTool:  toolName = SubAgentDefinition.toolName
        case .userAskTool:   toolName = UserAskTool.name
        case .text, .thinking, .info: toolName = "unknown"
        }

        // Pretty-print the input JSON when possible; otherwise emit raw.
        let inputBlock: String
        if let raw = block.toolInputArgs, !raw.isEmpty {
            if let data = raw.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data),
               let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
               let prettyStr = String(data: pretty, encoding: .utf8) {
                inputBlock = prettyStr
            } else {
                inputBlock = raw
            }
        } else {
            inputBlock = "(no input captured)"
        }

        // Result text: prefer the live block content, fall back to the
        // snapshot text matched by toolUseId.
        var resultText = block.content
        if resultText.isEmpty, let tuId = block.toolUseId,
           let snap = toolSnapshots.first(where: { $0.id == tuId }) {
            resultText = snap.snapshot.text ?? ""
        }
        let hasScreenshot = block.imageFilePath != nil
            || (block.toolUseId.flatMap { tuId in toolSnapshots.first(where: { $0.id == tuId }) }?.snapshot.type == .image)

        // Status string.
        let statusStr: String
        switch block.toolStatus {
        case .success:   statusStr = "success"
        case .failed:    statusStr = "failed"
        case .cancelled: statusStr = "cancelled"
        case .running:   statusStr = "running"
        case .streaming: statusStr = "streaming"
        case .none:      statusStr = "unknown"
        }

        var resultMeta = "(\(resultText.count) chars, \(statusStr)"
        if hasScreenshot { resultMeta += ", screenshot" }
        resultMeta += ")"

        return """
        ## Tool Call
        name: \(toolName)
        id: \(block.toolUseId ?? "(none)")
        input:
        \(inputBlock)

        ## Tool Result
        \(resultMeta)
        \(resultText)
        """
    }

    private var isStreaming: Bool {
        if case .streaming = block.toolStatus { return true }
        return false
    }

    private var isActive: Bool {
        switch block.toolStatus {
        case .streaming, .running: return true
        default: return false
        }
    }

    var body: some View {
        HStack {
            HStack(spacing: 8) {
                // Status indicator / icon
                statusOrIcon

                // Description text with bouncing dots during streaming
                HStack(spacing: 0) {
                    SearchHighlightText(displayText, blockId: block.id, field: .body, messageId: searchMessageId)
                        .font(.system(size: 13, weight: .medium))
                        // [T-subagent-control-capsule] Sub agent control calls
                        // title in the accent, every other tool in the normal
                        // text colour.
                        //
                        // Elsewhere the accent lives only on the icon, which is
                        // enough when the title names a file or a command — the
                        // text itself is the content. A control call's title IS
                        // the operation ("Sent a course correction"), and it
                        // belongs to the sub agent world the purple identifies;
                        // leaving it in the default colour made these read as
                        // ordinary tool calls that happened to have a purple
                        // glyph, which is what the report is about.
                        .foregroundStyle(isSubAgentControl ? accentColor : ChatColors.primaryText)
                        .lineLimit(1)
                    if isStreaming {
                        ForEach(0..<3, id: \.self) { i in
                            Text(".")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(ChatColors.primaryText)
                                .offset(y: dotsActive ? -2 : 1)
                                .animation(
                                    .easeInOut(duration: 0.35)
                                        .repeatForever(autoreverses: true)
                                        .delay(Double(i) * 0.12),
                                    value: dotsActive
                                )
                        }
                    }
                }
                .lineLimit(1)

                // Execution duration (shown after completion). The HH:mm:ss
                // start time is surfaced inside the detail view's bottom bar
                // (ToolLiveSheet.bottomBar) instead of here — the inline
                // pill list stays clean.
                if let dur = durationText {
                    Text(dur)
                        .font(.system(size: 11, weight: .regular, design: .monospaced))
                        .foregroundStyle(ChatColors.tertiaryText)
                        // [FIX-261026-08] A capped capsule cuts its title,
                        // never the duration.
                        .fixedSize()
                }

                // Stop button for running commands
                if case .running = block.toolStatus {
                    Button {
                        onStop?()
                    } label: {
                        // Visual: 10×10 red square unchanged. Hit area enlarged to
                        // 24×24 via an expanded contentShape, while the negative
                        // padding pins the *layout* footprint back to 18×18 so the
                        // capsule width/height is identical to before.
                        RoundedRectangle(cornerRadius: 2)
                            .fill(.red)
                            .frame(width: 10, height: 10)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                            .padding(-3)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(Color(UIColor.systemGray6))
            .clipShape(Capsule())
            .overlay(
                Group {
                    if isActive {
                        ShimmerOverlay()
                            .clipShape(Capsule())
                            .allowsHitTesting(false)
                    }
                }
            )
            .overlay(
                Capsule()
                    .stroke(ChatColors.toolBorder, lineWidth: 0.5)
            )
            // [FIX-261026-03] Measurable as the list's last line, for the
            // tool preview tuck.
            .background(TailLineMarker())
            // [FIX-261026-08] Ends short of a trailing preview thumbnail.
            .toolCapsuleWidthCap()
            .contentShape(Capsule())
            .onTapGesture {
                detailBlock = block
            }
            .contextMenu {
                // [T-ios-msg-contextmenu-recursion-crash] Gate the eager menu
                // tree behind an Equatable key so this tool cell's body churn
                // during `gh`/shell streaming doesn't rebuild + re-diff the menu
                // subtree every frame (part of the deep ContextMenuModifier
                // recursion in incident 98E8805F). `toolDetailsClipboard` is read
                // lazily at TAP time, so the key only tracks structure: the tool
                // (blockId), whether the Re-run branch is shown (isProcessing),
                // and whether the memory-Undo branch is shown. All three are
                // cheap reads — the expensive payloads (clipboard dump, written
                // memory text) are built at tap time, never in the key.
                EquatableMenuGate(key: ToolMenuKey(
                    blockId: block.id,
                    isProcessing: vm.isProcessing,
                    canRevokeMemoryWrite: isRevocableMemoryWrite,
                    canSearchInChat: searchHighlights?.openSearch != nil
                )) {
                    // [T-ios-tool-bubble-longpress-menu]
                    Button {
                        UIPasteboard.general.string = toolDetailsClipboard
                    } label: {
                        Label(AppLocalized("Copy Tool Details"), systemImage: "doc.on.doc")
                    }
                    // [T-in-chat-search] Read at tap time, like the clipboard dump.
                    if let open = searchHighlights?.openSearch {
                        Button {
                            open(nil)
                        } label: {
                            Label(AppLocalized("Search in Chat"), systemImage: "magnifyingglass")
                        }
                    }
                    // [T-ios-retry-hide-when-processing] Only expose the
                    // destructive Re-run action when the agent loop is idle.
                    // Re-running mid-stream would tear down an in-flight turn
                    // and confuse downstream state — hide both the divider and
                    // the button as a group so the menu doesn't leave a
                    // trailing separator with nothing under it.
                    if !vm.isProcessing {
                        Divider()
                        Button(role: .destructive) {
                            // Re-run the whole assistant turn that owns this
                            // tool_use. Routed via notification so we don't have
                            // to thread a vm closure through the 4-layer cell
                            // hosting chain — AIChatView's RerunFromToolBlockListener
                            // maps blockId → owning assistant msg → preceding user
                            // msg → vm.retryFromMessage.
                            NotificationCenter.default.post(
                                name: .rerunFromToolBlock,
                                object: nil,
                                userInfo: ["blockId": block.id]
                            )
                        } label: {
                            Label(AppLocalized("Re-run From Here"), systemImage: "arrow.clockwise")
                        }
                    }
                    // [T-ios-memory-write-revoke] Undo the daily-log entry this
                    // memory_write produced, without a detour through
                    // Memories in Session → detail sheet. Only appears for a
                    // memory_write that carries input args.
                    if isRevocableMemoryWrite {
                        Divider()
                        Button(role: .destructive) {
                            showRevokeMemoryAlert = true
                        } label: {
                            Label(AppLocalized("Undo This Memory Write"), systemImage: "trash.slash")
                        }
                    }
                }
                .equatable()
            }
            // [T-tool-bg-suspended-hint] Yellow ⓘ just outside the capsule's
            // trailing edge when this tool was likely suspended by the OS in the
            // background. Tapping shows an alert offering to enable enhanced
            // background (deep-links to Settings → Permissions → Background).
            if showBgSuspendedHint {
                Button {
                    showBgHintAlert = true
                } label: {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.yellow)
                }
                .buttonStyle(.plain)
                .padding(.leading, 6)
                .accessibilityLabel(Text(AppLocalized("Background suspension info")))
            }
            Spacer(minLength: 0)
        }
        .alert(
            bgHintRanSlowly
                ? AppLocalized("Ran slowly in the background")
                : AppLocalized("Task may have been paused"),
            isPresented: $showBgHintAlert
        ) {
            Button(AppLocalized("Go Enable")) {
                // Deep-link to Settings → Permissions → Background, nudging the
                // recommended rows ON — they highlight only while still OFF
                // (= minis://settings/background?focus=…:true,…:true). Location
                // Tracking is included too: it is the background heartbeat that
                // keeps the Live Activity refreshing.
                DeepLinkCoordinator.shared.setFocus(
                    rawQueryValue: BackgroundInterruptionTracker.enableFocusQuery)
                DeepLinkCoordinator.shared.pendingSettingsTarget = .background
            }
            Button(AppLocalized("Maybe Later"), role: .cancel) {}
        } message: {
            Text(bgHintRanSlowly
                 // Deliberately mechanism-free (no audio / continued-task
                 // wording): App Review reads this text.
                 ? AppLocalized("This tool ran slowly in the background. Turning on Enhanced Background helps background tasks run faster.")
                 : AppLocalized("This tool may have been paused by the system while running in the background. Enable enhanced background execution to improve background task reliability."))
        }
        // [T-ios-memory-write-revoke] Mirrors the Revoke Memory confirmation in
        // SessionMemoryView: confirm, then report the outcome in place — the
        // user stays in the transcript, no navigation. The bubble itself is
        // left alone; only the underlying daily-log file changed.
        .alert(
            AppLocalized("Revoke Memory"),
            isPresented: $showRevokeMemoryAlert
        ) {
            Button(AppLocalized("Cancel"), role: .cancel) {}
            Button(AppLocalized("Revoke"), role: .destructive) {
                // The menu item is gated on the cheap enum+args check, so the
                // `content` parse can still come back empty here (malformed or
                // still-streaming args). Report that rather than failing silently.
                if let written = memoryWriteContent {
                    revokeMemoryResult = MemoryWriteRevoker.revoke(writtenContent: written)
                } else {
                    revokeMemoryResult = AppLocalized("No written content to revoke.")
                }
                showRevokeMemoryResultAlert = true
            }
        } message: {
            Text(AppLocalized("Remove this memory entry from the daily log? This cannot be undone."))
        }
        .alert(revokeMemoryResult ?? "", isPresented: $showRevokeMemoryResultAlert) {
            Button(AppLocalized("OK")) {}
        }
        .onChange(of: isStreaming) { streaming in
            dotsActive = streaming
        }
        .onAppear {
            if isStreaming {
                dotsActive = true
            }
        }
    }

    // MARK: - Status / Icon

    @ViewBuilder
    private var statusOrIcon: some View {
        Image(systemName: icon)
            .font(.system(size: 13))
            .foregroundStyle(iconColor)
    }

    private var iconColor: Color {
        switch block.toolStatus {
        // [T-subagent-control-capsule] A sub agent control call keeps its
        // accent when it succeeds, instead of turning the universal green.
        //
        // Green answers "did this tool work", which every other capsule needs
        // because they are all the same colour once finished. These are the
        // exception: their accent is what says "this was the model operating
        // on its sub agents", and that identity is exactly what the reader is
        // scanning for in a transcript full of tool calls — a succeeded
        // control call rendered green was indistinguishable from a shell
        // command. Failure and cancellation still override, since those must
        // read as problems before they read as anything else.
        case .success where isSubAgentControl: return accentColor
        case .success: return .green
        case .failed: return .red
        case .cancelled: return .yellow
        default: return accentColor
        }
    }

    /// True for a status / steer / resume / cancel call on a sub agent.
    /// `isControlOnly`, not `controlSummary`: same answer, and this is read on
    /// every body pass of every tool capsule — no point building a localized
    /// label only to compare it against nil.
    private var isSubAgentControl: Bool { HelperBlockInfo.isControlOnly(block) }

    /// Formatted execution duration (e.g. "1.2s", "45s", "2m 10s").
    private var durationText: String? {
        guard let dur = block.toolDuration else { return nil }
        if dur < 1 { return String(format: "%.1fs", dur) }
        if dur < 60 { return String(format: "%.0fs", dur) }
        let mins = Int(dur) / 60
        let secs = Int(dur) % 60
        return "\(mins)m \(secs)s"
    }

}



// MARK: - Tool Group Row (folded run of tool calls)

/// [T-fold-consecutive-tools] The one line that stands in for a folded run of
/// tool calls: "› Ran 5 tools", then a red "1 failed" / grey "1 cancelled"
/// when any member ended that way. Deliberately light — no fill, border or
/// icons — so it reads as a quiet summary between two replies rather than
/// another capsule. Type breakdown and durations live on the member capsules,
/// visible once the row is expanded.
///
/// Tapping posts `.toolGroupToggled` (object: `firstBlockId`) instead of
/// calling back into the list: the list owns the expanded state and the
/// height invalidation, the same split the thinking block uses.
struct ToolGroupRowView: View {
    let firstBlockId: UUID
    let toolCount: Int
    let failedCount: Int
    let cancelledCount: Int
    /// [T-fold-tool-duration] Summed execution time of the folded calls.
    var duration: TimeInterval? = nil
    let isExpanded: Bool

    /// Fixed so the list can estimate the row exactly (see
    /// `estimateItemHeight`), with no first-measure correction.
    static let rowHeight: CGFloat = 28

    private var title: String { AppLocalized("Ran \(toolCount) tools") }
    private var failedText: String { AppLocalized("\(failedCount) failed") }
    private var cancelledText: String { AppLocalized("\(cancelledCount) cancelled") }
    private var durationText: String? { duration.map(Self.durationText) }

    /// The tool capsule's own duration format ("0.4s", "45s", "2m 10s"), so
    /// the total reads like the per-call times it adds up.
    static func durationText(_ dur: TimeInterval) -> String {
        if dur < 1 { return String(format: "%.1fs", dur) }
        if dur < 60 { return String(format: "%.0fs", dur) }
        let mins = Int(dur) / 60
        let secs = Int(dur) % 60
        return "\(mins)m \(secs)s"
    }

    private var accessibilityText: String {
        var parts = [title]
        if let durationText { parts.append(durationText) }
        if failedCount > 0 { parts.append(failedText) }
        if cancelledCount > 0 { parts.append(cancelledText) }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text(title)
                if let durationText {
                    Text(verbatim: "·")
                    Text(verbatim: durationText).monospacedDigit()
                }
                if failedCount > 0 {
                    Text(verbatim: "·")
                    Text(failedText).foregroundStyle(.red)
                }
                if cancelledCount > 0 {
                    Text(verbatim: "·")
                    Text(cancelledText)
                }
            }
            .font(.system(size: 13))
            .foregroundStyle(ChatColors.secondaryText)
            .lineLimit(1)
            .padding(.horizontal, 4)
            .frame(height: Self.rowHeight)
            // [FIX-261026-03] Measurable as the list's last line, for the
            // tool preview tuck.
            .background(TailLineMarker())
            // [FIX-261026-08] Ends short of a trailing preview thumbnail.
            .toolCapsuleWidthCap()
            .contentShape(Rectangle())
            .onTapGesture {
                NotificationCenter.default.post(name: .toolGroupToggled, object: firstBlockId)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityHint(isExpanded ? AppLocalized("Hides the tool calls") : AppLocalized("Shows each tool call"))
            .accessibilityAddTraits(.isButton)
            Spacer(minLength: 0)
        }
    }
}

/// Listens for `.rerunFromToolBlock` and drives the re-run. Extracted into
/// its own ViewModifier (like ChatInputAppendListener) to keep AIChatView's
/// body within the Swift type-checker budget. [T-ios-tool-bubble-longpress-menu]
///
/// "Re-run from here" semantics (block boundary —
/// T-ios-rerun-from-tool-block-position): re-run from the exact point this
/// tool_use was about to be issued. retryFromToolBlock keeps the blocks
/// BEFORE the target tool_use within its assistant turn, drops the target
/// block + later blocks in that turn + all later messages (rewriting the
/// trimmed assistant row in the DB), then re-runs the agent loop. If the
/// target is the first block with nothing preceding it, that path degrades
/// to a preceding-user-message truncation automatically.
struct RerunFromToolBlockListener: ViewModifier {
    let vm: AIChatViewModel

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: .rerunFromToolBlock)) { note in
            guard let blockId = note.userInfo?["blockId"] as? UUID else { return }
            vm.retryFromToolBlock(blockId: blockId)
            vm.forceScrollToBottom.send()
        }
    }
}

/// View-modifier wrapper around the `chatInputAppendRequested` listener.
/// Extracted out of AIChatView.body because that body sits at the Swift
/// type-checker's expression budget and inlining another `.onReceive` block
/// trips the "compiler unable to type-check this expression in reasonable
/// time" diagnostic.
/// Listens for `.dismissAllImmersivePresentations` and calls the host
/// view's clear method. Extracted into its own modifier so AIChatView's
/// body type stays demangleable — adding the onReceive directly to body
/// trips the Swift type-checker timeout (same class of issue as the
/// 2026-04-17 inputBar / 2026-05-24 attachmentMenu blow-ups).
struct DismissImmersiveCoversListener: ViewModifier {
    let onDismiss: () -> Void

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: .dismissAllImmersivePresentations)) { _ in
            onDismiss()
        }
    }
}

struct ChatInputAppendListener: ViewModifier {
    let vm: AIChatViewModel
    @Binding var inputFocused: Bool

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: .chatInputAppendRequested)) { note in
            guard let text = note.userInfo?["text"] as? String else { return }
            vm.appendToInputText(text)
            // Focus the composer + pop the keyboard so the user can
            // immediately continue typing after a long-press → Add to Chat
            // Input. Independent of the post-reply auto-pop Settings
            // toggle (#354 / eb6d8164) — that gate is for *passive*
            // moments (reply finished, scroll, etc.); this is a direct
            // user gesture and should always focus. (T-add-to-input-focus)
            //
            // Async hop so the inputText `didSet` settles into the
            // composer's TextField before the focus binding flips —
            // without it the keyboard occasionally pops first and the
            // text appears mid-animation.
            DispatchQueue.main.async {
                inputFocused = true
            }
        }
    }
}

// MARK: - Thinking Block View

/// [T-thinkperf-release-displaylink] Retired hitch monitor.
///
/// This was a CADisplayLink that ticked at 60fps for the entire life of an
/// expanded, streaming thinking block, logging frame gaps > 100ms plus a
/// per-second frame summary. It was pure instrumentation for
/// T-thinking-stream-jank: nothing ever read it but its own log lines.
///
/// It has been removed rather than `#if DEBUG`-gated, for two reasons:
///
///  1. It shipped. The originating commit (7573e28b8) called it "cheap enough
///     to stay on in Debug" but never gated it, so every Release build ran the
///     display link in the field. A 60fps timer's cost is not its tick body
///     (85ms of main-thread CPU across a 209s Time Profiler trace, 2026-08-11)
///     but the main-thread wake-up it forces every frame, which keeps the CPU
///     out of idle. `stop()` only began a 25s grace window, so it kept ticking
///     for 18s after the stream ended — observed at 172-190s while the app was
///     otherwise idle at ~15ms/s. That is the shape of a battery complaint,
///     and a CPU-percentage view hides it.
///  2. A display link perturbs exactly what it claims to measure: holding the
///     frame pipeline active changes the frame timing being sampled.
///
/// The jank it was built to investigate was diagnosed and fixed (the follow
/// trigger moved from per-delta to flush pace). Should that work resume, prefer
/// Instruments over a permanent in-app probe on a per-frame path.
///
/// The type is kept as an inert stub so call sites stay put and no behaviour
/// depends on whether a probe happens to be compiled in.
@MainActor
final class ThinkingHitchMonitor {
    static let shared = ThinkingHitchMonitor()

    /// Retained so `ThinkingBlockView` keeps compiling; nothing reads it.
    var bodyEvalCount = 0
    var contentLenProvider: (() -> Int)?

    func start(owner: UUID) {}
    func stop(owner: UUID) {}
}

/// [T-thinking-autoexpand-toggle-longpress] "Expand Thinking While Streaming"
/// (Settings > Appearance > Deep Thinking), also offered on a thinking block's
/// long-press menu. One owner for the key and its default.
enum ThinkingAutoExpand {
    static let key = "chat.autoExpandThinking"
    static var isOn: Bool { (UserDefaults.standard.object(forKey: key) as? Bool) ?? true }

    /// Menu toggle. `get` runs when the menu opens, so the checkmark is never
    /// stale and no cell has to observe the setting. `liveBlock` is asked at
    /// tap time for the thinking block streaming right now (nil otherwise).
    static func binding(liveBlock: @escaping () -> AssistantBlock?) -> Binding<Bool> {
        Binding(get: { isOn }, set: { set($0, liveBlock: liveBlock()) })
    }

    /// Saves the setting and applies it to the block streaming right now, so
    /// the change is visible at once — unless the user already opened or
    /// closed that block by hand, which always wins (same rule as the
    /// auto-expand and auto-collapse in ThinkingBlockView).
    static func set(_ on: Bool, liveBlock: AssistantBlock?) {
        UserDefaults.standard.set(on, forKey: key)
        guard let b = liveBlock, !b.thinkingUserToggled, b.isThinkingExpanded != on else { return }
        if on { b.flushThinkingBuffer() }
        b.isThinkingExpanded = on
        // The cell caches its height by width; re-measure for the new state
        // (the post the auto-collapse path needs too — see below).
        NotificationCenter.default.post(name: .thinkingBlockToggled, object: b.id)
    }
}

struct ThinkingBlockView: View {
    @ObservedObject var block: AssistantBlock
    let isStreaming: Bool

    // [T-thinking-scroll-followback GH#125] Per-view follow state. Reset on
    // cell reuse / re-entry is fine — a fresh view simply follows again.
    @State private var thinkingUserScrolledAway = false
    @State private var lastThinkingDragAt: Date = .distantPast
    @State private var frozenThinkingContent: String? = nil
    /// [T-thinking-expand-stuck-height] Body height (capped like the
    /// ScrollView) last reported to the list, so a streaming expanded block
    /// asks for a re-measure once per line of growth, not per flush.
    @State private var lastReportedBodyHeight: CGFloat = 0

    /// The expanded body's height cap (the ScrollView's maxHeight).
    static let bodyMaxHeight: CGFloat = 300
    /// Growth that triggers a re-measure: about one 13pt line with spacing.
    static let bodyRemeasureStep: CGFloat = 20

    /// Bind to block.isThinkingExpanded so state survives cell reuse and triggers cell re-sizing.
    private var isExpanded: Binding<Bool> {
        Binding(
            get: { block.isThinkingExpanded },
            set: { block.isThinkingExpanded = $0 }
        )
    }

    init(block: AssistantBlock, isStreaming: Bool) {
        self.block = block
        self.isStreaming = isStreaming
        // Auto-expand-on-stream is handled in `.onAppear` (gated by block.id)
        // rather than from `init`. Mutating @Published from a SwiftUI view
        // initializer fires for every cell-reuse pass and was reaching the
        // wrong block when the cell was being recycled between an earlier
        // (frozen) thinking block and the currently-streaming one — manifesting
        // as "tap an old thinking block, see the streaming block's content."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 6) {
                Image("ThinkingIcon")
                    .resizable()
                    .frame(width: 14, height: 14)
                    .foregroundStyle(.blue)
                Text(AppLocalized("Deep Thinking"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.blue)
                if isStreaming {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.blue)
                }
                Spacer()
                // [T-thinking-count-beside-chevron] The character count sits at
                // the RIGHT end, tight against the chevron, matching Android
                // (ChatAssistantMessageUI.kt: weight(1f) → count → 4dp → icon).
                //
                // It used to sit immediately after the title, on the left of the
                // spacer, so the two platforms disagreed. The 4pt gap is the
                // HStack's own `spacing: 6` overridden locally — the enclosing
                // spacing would otherwise put 6pt here and the number would not
                // read as belonging to the chevron.
                HStack(spacing: 4) {
                    if block.content.count > 0 || block.thinkingContentBuffer.count > 0 {
                        let charCount = max(block.content.count, block.thinkingContentBuffer.count)
                        Text(charCount > 1000 ? "\(charCount / 1000)K" : "\(charCount)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.blue.opacity(0.6))
                    }
                    Image(systemName: isExpanded.wrappedValue ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.blue.opacity(0.5))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .onTapGesture {
                // Mark before flipping so any concurrent stream-end collapse
                // observer in this view sees `thinkingUserToggled = true`
                // and bails out instead of stomping the user's choice.
                // The collection view's cached height is invalidated by the
                // `onChange(of: isThinkingExpanded)` observer below — single
                // source of truth so the auto-collapse path stays in sync.
                AppLogger(category: "ThinkingCollapse").info("[ThinkingCollapse] tap block=\(block.id.uuidString.prefix(8)) wasExpanded=\(isExpanded.wrappedValue) streaming=\(isStreaming) contentLen=\(block.content.count)")
                block.thinkingUserToggled = true
                if !isExpanded.wrappedValue {
                    block.flushThinkingBuffer()
                }
                isExpanded.wrappedValue.toggle()
            }

            // Content — only visible when expanded, windowed to the tail
            // to prevent UI freeze on very long thinking (T-thinking-render-perf-ios).
            if isExpanded.wrappedValue, !block.content.isEmpty {
                // [T-thinking-stream-window] While STREAMING, shrink the tail
                // window 8000 → 2000: every flush re-lays-out the whole Text
                // on the main thread, and an 8K plain-text relayout per flush
                // is the reported "5K starts to lag, 10K unusable" jank (the
                // hitch cost scales with the WINDOW, not the total). Reading
                // the live tail only needs the recent context; the full 8K
                // window comes back the moment streaming ends.
                let windowSize = isStreaming ? 2000 : 8000
                let total = block.content.count
                let isTruncated = total > windowSize
                let displayContent: String = frozenThinkingContent ?? {
                    // [T-thinkperf-release-displaylink] The slice timing and
                    // body-eval counter that used to wrap this closure are gone.
                    // It runs on EVERY body evaluation of an expanded thinking
                    // block, so it paid two CFAbsoluteTimeGetCurrent calls per
                    // eval to feed a counter only ThinkPerf's own log lines read.
                    // The question it existed to answer — do body re-evals track
                    // per-token contentUpdateSeq rather than the flush? — was
                    // answered (they did) and fixed.
                    guard isTruncated else { return block.content }
                    let startIdx = block.content.index(block.content.endIndex, offsetBy: -windowSize)
                    let cleanStart = block.content[startIdx...].firstIndex(of: "\n")
                        .map { block.content.index(after: $0) } ?? startIdx
                    return String(block.content[cleanStart...])
                }()

                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            if isTruncated {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text("Showing last \(displayContent.count / 1000)K of \(total / 1000)K characters", comment: "Thinking window truncation hint")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                    // [FEAT-261019-11 GH#467] Full text in a sheet,
                                    // only once streaming ended: `isStreaming` is
                                    // false for a finished block (and for one a
                                    // later block already followed), so the entry
                                    // never appears, and cannot be tapped, while
                                    // this block is still growing.
                                    if !isStreaming {
                                        Button {
                                            ThinkingFullSheet.present(text: block.content)
                                        } label: {
                                            Text("Show full thinking")
                                                .font(.system(size: 11, weight: .medium))
                                        }
                                        .buttonStyle(.borderless)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.bottom, 4)
                            }
                            // [T-thinking-stream-jank] textSelection(.enabled)
                            // makes SwiftUI Text substantially more expensive
                            // per layout; selecting text that is actively
                            // moving is useless anyway — enable it only once
                            // streaming finished.
                            let thinkingText = Text(displayContent)
                                .font(.system(size: 13))
                                .foregroundStyle(ChatColors.tertiaryText)
                                .lineSpacing(3)
                            Group {
                                if isStreaming {
                                    thinkingText
                                } else {
                                    thinkingText.textSelection(.enabled)
                                }
                            }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                // [FEAT-261105-13] Right-to-left thinking text reads
                                // and aligns right-to-left; the header stays put.
                                .contentTextDirection(displayContent)
                                .padding(.horizontal, 12)
                                .padding(.bottom, 10)
                                .id("thinkingBottom")
                        }
                        // [T-thinking-expand-stuck-height] Report the body's
                        // natural height so the list can grow the cell with it.
                        .background(GeometryReader { g in
                            Color.clear.preference(key: ThinkingBodyHeightKey.self, value: g.size.height)
                        })
                    }
                    .frame(maxHeight: Self.bodyMaxHeight)
                    .onPreferenceChange(ThinkingBodyHeightKey.self) { height in
                        remeasureIfGrown(height)
                    }
                    // [T-thinking-scroll-followback GH#125] User-intent gate,
                    // Android parity (ChatAssistantMessageUI.kt): mark
                    // scrolled-away ONLY when a real finger drag moved the view
                    // off the bottom — programmatic scrollTo offsets must not
                    // set it, or follow would permanently disarm. Deployment
                    // target is iOS 16 (no onScrollPhaseChange), so "real drag"
                    // = a simultaneous DragGesture seen within the last 350ms.
                    // A downward drag inside the box means "show me earlier
                    // text" — that IS the scrolled-away intent, and unlike a
                    // geometry probe it cannot be spoofed by our own
                    // programmatic scrollTo (which fires no gesture). An
                    // upward drag (heading back toward the tail) re-arms
                    // following, as does the stream ending.
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 6)
                            .onEnded { value in
                                lastThinkingDragAt = Date()
                                if value.translation.height > 12 {
                                    if !thinkingUserScrolledAway {
                                        thinkingUserScrolledAway = true
                                        frozenThinkingContent = displayContent
                                        AppLogger(category: "ThinkPerf").info("[ThinkPerf] user scrolled away (dy=\(Int(value.translation.height))) — follow paused, content frozen at \(displayContent.count) chars")
                                    }
                                } else if value.translation.height < -12, thinkingUserScrolledAway {
                                    thinkingUserScrolledAway = false
                                    frozenThinkingContent = nil
                                    AppLogger(category: "ThinkPerf").info("[ThinkPerf] user scrolled back (dy=\(Int(value.translation.height))) — following resumed")
                                }
                            }
                    )
                    // [T-thinking-stream-jank] Follow the tail at FLUSH pace
                    // (content updates every 0.3s), not per token. The old
                    // trigger was the per-delta contentUpdateSeq — with it
                    // @Published, an expanded block re-ran body + an animated
                    // scrollTo for every delta (~60-105/s measured); the flush
                    // pace is ~3-4/s for the same visual result.
                    .onChange(of: block.content.count) { len in
                        guard isStreaming, !thinkingUserScrolledAway else { return }
                        // [T-thinkperf-release-displaylink] Removed: this fired on
                        // every content flush of a streaming thinking block, and
                        // building the interpolated string cost more than the log
                        // call. The two scroll-gesture lines above stay — they
                        // fire once per user drag, not per flush.
                        // Animated follow only for short content — animating a
                        // long text's scroll re-lays-out every frame of the
                        // 0.15s animation; a jump is one layout.
                        if len > 3000 {
                            proxy.scrollTo("thinkingBottom", anchor: .bottom)
                        } else {
                            withAnimation(.linear(duration: 0.15)) {
                                proxy.scrollTo("thinkingBottom", anchor: .bottom)
                            }
                        }
                    }
                    .onChange(of: isStreaming) { streaming in
                        if !streaming {
                            thinkingUserScrolledAway = false
                            frozenThinkingContent = nil
                        }
                    }
                }
            }
        }
        // [T-thinking-stream-jank] Hitch monitor runs while this block is
        // EXPANDED — streaming or static. The refined report says the jank is
        // tied to the expanded state itself (collapse instantly recovers), so
        // the monitor must also capture expanded-static interactions (list
        // scrolling, new messages arriving) to compare against collapsed.
        .task(id: isExpanded.wrappedValue) {
            if isExpanded.wrappedValue {
                ThinkingHitchMonitor.shared.contentLenProvider = { [weak block] in
                    block?.thinkingContentBuffer.count ?? -1
                }
                ThinkingHitchMonitor.shared.start(owner: block.id)
            } else {
                ThinkingHitchMonitor.shared.stop(owner: block.id)
            }
        }
        .onDisappear {
            ThinkingHitchMonitor.shared.stop(owner: block.id)
        }
        .background(Color.blue.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.blue.opacity(0.15), lineWidth: 0.5)
        )
        .task(id: block.id) {
            // One-shot per-block auto-expand. Runs when this cell first hosts
            // a given thinking block (block.id is stable across content
            // updates) and only flips state if the user hasn't taken control.
            // [T-thinking-auto-expand-toggle] Gated on the Appearance setting
            // (default ON = historical behavior). When the user turned it off,
            // new streaming thinking blocks stay collapsed; a manual tap still
            // expands them (and sets thinkingUserToggled, so nothing here
            // fights the user either way).
            if ThinkingAutoExpand.isOn, isStreaming, !block.thinkingUserToggled, !block.isThinkingExpanded {
                block.isThinkingExpanded = true
            }
        }
        .onChange(of: isStreaming) { streaming in
            // Auto-collapse when streaming for THIS block ends, but only if
            // the user hasn't manually toggled it. Without the user-touched
            // gate, the streaming-end transition stomped a tap the user did
            // on an earlier thinking block while a later one was still live.
            if !streaming, !block.thinkingUserToggled {
                AppLogger(category: "ThinkingCollapse").info("[ThinkingCollapse] auto-collapse block=\(block.id.uuidString.prefix(8)) streaming→false userToggled=false contentLen=\(block.content.count)")
                block.isThinkingExpanded = false
                // [T-ios-thinking-autocollapse-no-post] Post the invalidation
                // HERE rather than relying on the `.onChange(of:)` below.
                //
                // Field evidence (2026-08-13 device log): `auto-collapse` fired
                // 6 times while `[ThinkingCollapse] post` fired 0 times. The
                // observer never ran, because this write happens inside another
                // `onChange` handler in the same view update — SwiftUI compares
                // `isThinkingExpanded` before and after that update as a whole,
                // and the write is not observed as a transition. A manual tap is
                // its own update, which is why tapping to collapse always worked
                // and only the stream-end auto-collapse left a gap.
                //
                // Without the post, `SelfSizingCell`'s width-keyed dedup keeps
                // answering with the EXPANDED height (the cache the
                // `.thinkingBlockToggled` receiver exists to clear), so the pill
                // draws collapsed inside a frame still sized for the expanded
                // body — the blank strip under the first thinking block.
                //
                // Posting from both places is safe: the receiver only clears
                // caches and reconfigures, and a duplicate notification
                // re-measures to the same height.
                NotificationCenter.default.post(name: .thinkingBlockToggled,
                                                object: block.id)
            } else if !streaming {
                AppLogger(category: "ThinkingCollapse").info("[ThinkingCollapse] stream-end-skip block=\(block.id.uuidString.prefix(8)) userToggled=\(block.thinkingUserToggled) currentlyExpanded=\(block.isThinkingExpanded)")
            }
        }
        .onChange(of: block.isThinkingExpanded) { newValue in
            // [T-thinking-expand-stuck-height] A fresh expansion re-arms the
            // growth reporting below.
            if !newValue { lastReportedBodyHeight = 0 }
            // Single source of truth for cell-height invalidation: fires
            // for BOTH manual taps and the stream-end auto-collapse path
            // above. Previously only the tap gesture posted this, so when
            // a long thinking block auto-collapsed at stream end, the
            // UICollectionView kept the expanded cell height (~300pt) and
            // rendered a tall empty gap below the pill — see 2026-05-17
            // screenshot bug.
            AppLogger(category: "ThinkingCollapse").info("[ThinkingCollapse] post block=\(block.id.uuidString.prefix(8)) expanded=\(newValue) userToggled=\(block.thinkingUserToggled) streaming=\(isStreaming)")
            NotificationCenter.default.post(name: .thinkingBlockToggled,
                                            object: block.id)
        }
    }
}

extension ThinkingBlockView {
    /// [T-thinking-expand-stuck-height] Grow the list cell with a STREAMING,
    /// expanded thinking body.
    ///
    /// Field report: with "Expand Thinking While Streaming" on, a new thinking
    /// block looked collapsed — chevron up, no text. Reproduced on device
    /// (log: `post … expanded=true streaming=true`, then `POST … frameH=40.0
    /// delta=0.0`): the auto-expand fires as the block appears, when its text
    /// is still empty, so the body is not rendered and the cell measures at
    /// the 40pt header height. The list then serves that cached height — the
    /// only re-measure trigger was `.thinkingBlockToggled`, sent on
    /// expand/collapse — so the body stayed clipped while the text streamed
    /// in, until the user collapsed and re-expanded it. A block expanded by
    /// hand while its text was still short froze the same way.
    ///
    /// So while streaming, report the body's natural height and request a
    /// re-measure (the same notification, which clears both height caches and
    /// reconfigures the cell) whenever it has grown by about a line, and once
    /// more when it reaches the ScrollView cap. After the cap the cell no
    /// longer changes, so the requests stop; a long block costs ~15 of them.
    /// Not while static: a finished block's height only changes on a toggle,
    /// which already posts.
    func remeasureIfGrown(_ naturalHeight: CGFloat) {
        guard isStreaming, isExpanded.wrappedValue,
              let shown = Self.remeasureHeight(natural: naturalHeight, lastReported: lastReportedBodyHeight)
        else { return }
        lastReportedBodyHeight = shown
        NotificationCenter.default.post(name: .thinkingBlockToggled, object: block.id)
    }

    // Kept byte-identical with MinisTests/Standalone/ThinkingExpandHeightTests.swift.
    // BEGIN remeasureHeight
    /// The capped body height to report, or nil when the cell need not be
    /// re-measured: the first visible height, each ~line of growth, and the
    /// moment the cap is reached — never again once capped.
    static func remeasureHeight(natural: CGFloat, lastReported: CGFloat,
                                cap: CGFloat = bodyMaxHeight, step: CGFloat = bodyRemeasureStep) -> CGFloat? {
        let shown = min(natural, cap)
        let firstReport = lastReported == 0 && shown > 0
        let grownALine = shown - lastReported >= step
        let reachedCap = shown >= cap && lastReported < cap
        return (firstReport || grownALine || reachedCap) ? shown : nil
    }
    // END remeasureHeight
}

/// [T-thinking-expand-stuck-height] Natural height of an expanded thinking
/// body (inside its ScrollView), read by `ThinkingBlockView`.
private struct ThinkingBodyHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: - Typing Indicator

struct TypingIndicator: View {
    @State private var dotOffsets: [Bool] = [false, false, false]
    /// Live Soul name so the indicator reads "<custom name> is thinking…" when
    /// the user has renamed the assistant in Soul settings. Updates via
    /// `.soulMdChanged` Notification — same wiring used by `AssistantSoulName`.
    @State private var soulName: String = SoulDiag.nameForUI("TypingIndicator.init", trimmed: true)

    var body: some View {
        // The thinking-level badge that used to trail this indicator was
        // removed — the nav-bar title (AIChatView.thinkingLevelBadge) is now
        // the single place that shows and changes the thinking level, so a
        // duplicate here was redundant. ThinkingLevelSheetView is unchanged;
        // it's still presented from the nav-bar badge.
        HStack(spacing: 0) {
            Text("\(soulName) is thinking")
            ForEach(0..<3, id: \.self) { i in
                Text(".")
                    .offset(y: dotOffsets[i] ? -3 : 1)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .soulMdChanged)) { _ in
            soulName = SoulDiag.nameForUI("TypingIndicator.onReceive", trimmed: true)
        }
        .font(.system(size: 15, weight: .medium))
        .foregroundStyle(ChatColors.tertiaryText)
        .padding(.top, 0)
        .onAppear {
            for i in 0..<3 {
                withAnimation(
                    .easeInOut(duration: 0.4)
                        .repeatForever(autoreverses: true)
                        .delay(Double(i) * 0.15)
                ) {
                    dotOffsets[i] = true
                }
            }
        }
    }
}

// MARK: - Thinking Level Sheet

struct ThinkingLevelSheetView: View {
    let currentLevel: ThinkingLevel
    let availableLevels: [ThinkingLevel]
    let onSelect: (ThinkingLevel) -> Void

    var body: some View {
        NavigationStack {
            List {
                thinkingRow(level: .off, isSelected: !currentLevel.isEnabled)
                Section {
                    ForEach(availableLevels, id: \.self) { level in
                        thinkingRow(level: level, isSelected: currentLevel == level)
                    }
                }
            }
            .navigationTitle(AppLocalized("Thinking Intensity"))
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func thinkingRow(level: ThinkingLevel, isSelected: Bool) -> some View {
        Button {
            onSelect(level)
        } label: {
            HStack {
                Image("ThinkingIcon")
                    .resizable()
                    .frame(width: 16, height: 16)
                    .opacity(level == .off ? 0.4 : 1.0)
                Text(level.displayName)
                    .foregroundStyle(.primary)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.blue)
                        .fontWeight(.semibold)
                }
            }
        }
    }
}

// MARK: - Tool Copy Button

private struct ToolCopyButton: View {
    var accentColor: Color = .green
    let content: () -> String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = content()
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 11))
                .frame(width: 16, height: 16)
                .foregroundStyle(copied ? accentColor : accentColor.opacity(0.4))
        }
        .animation(.easeInOut(duration: 0.15), value: copied)
    }
}

// MARK: - [FIX-261107-17] Text that renders nothing

/// Whether an assistant text block draws nothing at all, so the list gives it
/// no row: no content, only whitespace, or only empty Markdown links (`[]()`).
///
/// Some models end every reply with a signature like "⚡[]()". When that is all
/// the text before a tool call, the block was just "[]()": the renderer drew
/// nothing, but the block was not empty, so it kept a full text row and left a
/// blank gap between two tool capsules (a test iPhone Duo, 2026-11-07).
enum AssistantTextVisibility {
    /// Longer text always has something to show; this keeps the check cheap
    /// on every snapshot pass.
    static let maxInvisibleLength = 256

    static func rendersNothing(_ content: String) -> Bool {
        if content.isEmpty { return true }
        guard content.utf8.count <= maxInvisibleLength else { return false }
        var rest = content.trimmingCharacters(in: .whitespacesAndNewlines)
        while let r = rest.range(of: #"\[\s*\]\(\s*\)"#, options: .regularExpression) {
            rest.removeSubrange(r)
        }
        return rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
