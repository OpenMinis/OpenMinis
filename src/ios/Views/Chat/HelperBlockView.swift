import SwiftUI

// [T-p2-helper-block-render] Dedicated rendering for a `delegate_task` block.
// The generic tool capsule / thumbnail / live sheet all print `block.content`,
// which for a helper is the live progress line and then the result JSON —
// correct data, wrong presentation. This file owns the three surfaces:
//   • `HelperBlockView`      — the inline block in the parent transcript
//   • `HelperThumbnailView`  — the floating tool bar's 100×65 preview
//   • `HelperDetailCard`     — the tool live sheet's content area
// All three read `HelperBlockInfo`, the single parser for both content shapes.

extension HelperBlockInfo {
    static func statusColor(_ status: String) -> Color {
        switch status {
        case "completed": return .green
        // [T-subagent-no-deliverable-status] Warning, not error: the run is
        // recoverable by re-delegating with a narrower task or a bigger
        // budget — the same "needs attention, nothing is broken" reading as
        // timeout/interrupted, which is the closest existing neighbour.
        case "no_deliverable": return .yellow
        case "cancelled", "timeout", "interrupted": return .yellow
        // Waiting its turn, not a problem — the accent, not a warning colour.
        case "queued": return HelperAccent.color
        // Never ran and never will — the same "needs attention, not broken"
        // yellow that interrupted uses.
        case "queue_lost": return .yellow
        // [T-subagent-error-surface] A run that genuinely failed IS red. It
        // used to fall through to the neutral default below, so a real error
        // looked the same as "the app cannot tell how this ended" — and with
        // an empty result it was reclassified to the yellow "No result", which
        // reads as "nothing to hand back" rather than "something broke".
        case "failed": return .red
        // [T-subagent-unknown-status-label] Neutral, not red. Red asserts the
        // run failed; an unrecognised or missing status only says the app does
        // not know how it ended, and the transcript may well be intact. Use
        // the same secondary grey the rest of the card's chrome uses so it
        // reads as "no information" rather than "error".
        default: return ChatColors.secondaryText
        }
    }
}

/// Shared accent for every helper surface (capsule, sheet header, block).
enum HelperAccent {
    /// [T-agent-accent-color] Electric violet — reads as "AI / tech" without
    /// colliding with the app's semantic hues (red = stop/error, green =
    /// done, yellow = warning/timeout, system blue = thinking). Slightly
    /// deeper in light mode for contrast on the light card, lifted in dark
    /// mode so it stays luminous on near-black.
    static let color = Color(UIColor { tc in
        tc.userInterfaceStyle == .dark
            ? UIColor(red: 0.64, green: 0.52, blue: 1.00, alpha: 1)   // #A385FF
            : UIColor(red: 0.45, green: 0.30, blue: 0.93, alpha: 1)   // #734DED
    })
    /// Glyph with its own circular background — for places that draw the
    /// icon bare (detail header, tool sheet nav bar). [T-agent-icon]
    static let icon = "person.2.circle.fill"
    /// Plain glyph for places that already sit it on a filled circle.
    static let glyph = "person.2.fill"

    /// [T-agent-toolname-display] A wire tool name made presentable:
    /// `shell_execute` -> "Shell execute", `browser-use` -> "Browser use".
    ///
    /// Only for display. Every lookup (icons, matching) keeps using the raw
    /// name — this is the last step before the text reaches a label.
    static func displayName(forTool name: String) -> String {
        let spaced = name.replacingOccurrences(of: "_", with: " ")
                         .replacingOccurrences(of: "-", with: " ")
        guard let first = spaced.first else { return spaced }
        return first.uppercased() + spaced.dropFirst()
    }

    /// SF Symbol for a child's tool name — the same vocabulary
    /// ToolLiveSheet.toolIcon uses for the parent's own blocks.
    static func symbol(forTool name: String) -> String {
        switch name {
        case "shell_execute": return "terminal"
        case "file_read", "read_file": return "doc.text"
        case "file_write", "write_file": return "doc.text.fill"
        case "file_edit", "edit_file": return "square.and.pencil"
        case "browser_use": return "globe"
        case "read_image": return "photo"
        case "memory": return "brain.head.profile"
        case SubAgentDefinition.toolName: return glyph
        case "web_search": return "magnifyingglass"
        default: return "wrench.and.screwdriver"
        }
    }
}

// MARK: - Inline block

struct HelperBlockView: View {
    @ObservedObject var block: AssistantBlock
    @Binding var detailBlock: AssistantBlock?
    @State private var pulse = false

    /// Set the moment Resume is tapped so the button cannot be pressed twice
    /// while the restart is in flight.
    @State private var resuming = false

    private var info: HelperBlockInfo { HelperBlockInfo.parse(block) }

    /// [T-in-chat-search] Set by the list cell; lets the title and status
    /// line carry search highlights.
    @Environment(\.chatSearchMessageId) private var searchMessageId

    /// The run the app lost when it was killed — the only status that offers
    /// a Resume. Finished / cancelled / timed-out runs ended by a decision.
    private func isInterrupted(_ i: HelperBlockInfo) -> Bool {
        if case .finished(let status, _, _, _, _, _, _, _) = i.phase { return status == "interrupted" }
        return false
    }

    /// [T-sub-agents-resume] Restart this interrupted sub agent. Its result
    /// goes back into THIS block and, through the job's followUpParent, to the
    /// parent model as a normal completion callback — so the conversation
    /// carries on as if the interruption had not happened.
    private func resume() {
        let childId = block.helperChildSessionId
            ?? (AIChatViewModel.parseDelegateResult(block.content)?["child_session_id"] as? String)
        guard let childId else { return }
        resuming = true
        Task { @MainActor in
            // The parent id comes from the CHILD SESSION ROW, not from the
            // environment: each cell is its own UIHostingConfiguration, a fresh
            // SwiftUI hierarchy that AIChatView's .environment does not reach
            // (see CollectionViewMessageListV3's note on that), so
            // @Environment(\.chatSessionId) would be nil here and the button
            // would silently do nothing.
            guard let child = await ChatStore.shared.getSession(childId),
                  let parentSid = child.parentSessionId,
                  await ChatStore.shared.sessionExists(id: parentSid) else {
                AppLogger(category: "HelperBlockView").warning("[agent] resume: no parent for child \(childId.prefix(8))")
                resuming = false
                return
            }
            // getOrCreate, not get: the parent's view model may have been
            // evicted since the app relaunched, and the resume has to work from
            // a transcript the user is looking at either way.
            let (parent, fresh) = ViewModelCache.shared.getOrCreate(for: parentSid)
            if fresh { await parent.loadSession() }
            let why = await parent.resumeInterruptedHelper(childSessionId: childId)
            if let why {
                AppLogger(category: "HelperBlockView").warning("[agent] resume refused — \(why)")
                // Let the user try again; the block still reads "interrupted".
                resuming = false
            }
            // On success the block flips to .running on its own and the button
            // goes with it, so `resuming` does not need clearing.
        }
    }

    /// [T-sub-agents-badge] The card's top-left chip: the generic label while
    /// the delegation starts up, the sub agent's own name once it is running.
    /// Both the built-in and a custom definition are named — the built-in's
    /// display name is a real name the user chose to see, not noise.
    private func badgeLabel(_ info: HelperBlockInfo) -> String {
        guard let n = info.agent?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty else {
            return AppLocalized("Agent")
        }
        return n == SubAgentDefinition.builtInName ? AppLocalized("General Sub Agent") : n
    }

    var body: some View {
        let info = self.info
        // [T-agent-block-height] ~25% taller than the first cut (46 → 58 pt)
        // with the extra going into line spacing, not just padding — the
        // two text lines sat too tight against each other.
        HStack(alignment: .center, spacing: 12) {
            leadingIcon(info)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    // [T-sub-agents-badge] Generic "Agent" while the
                    // delegation is starting; the sub agent's own name once
                    // the child is confirmed running. Named too early the
                    // badge would appear and then change, which reads as a
                    // glitch — HelperRunner sets the name at `markRunning`.
                    Text(badgeLabel(info))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(HelperAccent.color)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(HelperAccent.color.opacity(0.15))
                        .clipShape(Capsule())
                    SearchHighlightText(info.title, blockId: block.id, field: .title, messageId: searchMessageId)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ChatColors.primaryText)
                        .lineLimit(1)
                }
                secondLine(info)
            }
            Spacer(minLength: 4)
            if info.isRunning, let childId = block.helperChildSessionId {
                // [T-helper-block-stop-button] Classic stop-recording look:
                // red disc with a white rounded square cut out of it.
                Button {
                    // [T-sub-agents-stop-silent] Go through the registry, not
                    // straight to the child's `cancel()`. Stopping the child
                    // alone leaves the job running, so the backstop observer
                    // (`sessionLoopDidEnd`) finishes it — with `then` intact,
                    // which posts a "cancelled" callback into the parent. The
                    // parent then reads a failed sub-task and re-delegates it,
                    // which is exactly the restart the user pressed Stop to
                    // prevent. Cancelling through the registry stops the child
                    // AND drops that callback in one step.
                    // [T-stop-sibling-subagent] Cancel the whole sibling set,
                    // not just this child. A turn that fanned out into several
                    // agents keeps running if only one is stopped: the siblings
                    // report in, the parent reads a completed sub-task and
                    // delegates a fresh one — the user pressed Stop and watched
                    // a new agent start (real case 2026-09-07 19:59:08).
                    // Mute + cancel siblings live in the registry, shared with
                    // the child's own page ([T-subagent-stop-from-own-page]).
                    let stopped = AgentJobRegistry.shared.stopSubAgentByUser(
                        childSessionId: childId, reason: "user stopped this sub agent")
                    // No job behind it (the registry is in-memory, so a run
                    // from a previous process has none): stop the loop itself,
                    // which is all there is left to stop.
                    if stopped == 0 { ViewModelCache.shared.get(for: childId)?.cancel() }
                } label: {
                    ZStack {
                        Circle().fill(Color.red).frame(width: 24, height: 24)
                        RoundedRectangle(cornerRadius: 2).fill(Color.white).frame(width: 9, height: 9)
                    }
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalized("Stop agent"))
            } else if isInterrupted(info) {
                // [T-sub-agents-resume] Same slot as Stop, and its counterpart:
                // this is the block's primary control, so what it offers tracks
                // what the run needs. Once resumed the block turns .running and
                // Stop takes the slot back on its own.
                Button { resume() } label: {
                    ZStack {
                        Circle().fill(HelperAccent.color.opacity(resuming ? 0.25 : 1))
                            .frame(width: 24, height: 24)
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(resuming)
                .accessibilityLabel(AppLocalized("Resume sub agent"))
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ChatColors.tertiaryText)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(HelperAccent.color.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(HelperAccent.color.opacity(0.35), lineWidth: 0.8)
        )
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture { detailBlock = block }
        .onAppear { pulse = true }
        .accessibilityIdentifier("assistantDelegateBlock")
    }

    @ViewBuilder
    private func leadingIcon(_ info: HelperBlockInfo) -> some View {
        ZStack {
            Circle().fill(HelperAccent.color.opacity(0.15)).frame(width: 34, height: 34)
            if info.isRunning {
                ReattachingSpinner(size: 15, lineWidth: 2, color: HelperAccent.color)
            } else if case .finished(let status, _, _, _, _, _, _, _) = info.phase {
                // Queued is not a failure — it is waiting its turn, and an
                // exclamation mark read as something having gone wrong. Pause
                // matches the accent colour `statusColor` already gives it.
                Image(systemName: Self.finishedGlyph(status))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(HelperBlockInfo.statusColor(status))
            } else {
                Image(systemName: HelperAccent.glyph).font(.system(size: 13)).foregroundStyle(HelperAccent.color)
            }
        }
    }

    /// Glyph for a block that is no longer running: done, waiting, or wrong.
    private static func finishedGlyph(_ status: String) -> String {
        switch status {
        case "completed": return "checkmark"
        // [T-subagent-no-deliverable-status] Spelled out rather than left to
        // `default`: this status must never drift back to a checkmark, and the
        // whole point of the fix is that the glyph disagrees with "done".
        case "no_deliverable": return "exclamationmark"
        case "queued": return "pause.fill"
        // Not paused — it will never resume on its own.
        case "queue_lost": return "exclamationmark"
        default: return "exclamationmark"
        }
    }

    @ViewBuilder
    private func secondLine(_ info: HelperBlockInfo) -> some View {
        switch info.phase {
        case .starting:
            Text(AppLocalized("starting")).font(.system(size: 11)).foregroundStyle(ChatColors.secondaryText)
        case .running(let tool, let activity, let clock):
            HStack(spacing: 6) {
                if let tool {
                    HStack(spacing: 3) {
                        Image(systemName: HelperAccent.symbol(forTool: tool)).font(.system(size: 10, weight: .semibold))
                        Text(HelperAccent.displayName(forTool: tool)).font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(HelperAccent.color)
                    .lineLimit(1)
                    .fixedSize()
                }
                // [T-agent-inline-activity-first] No model name on this line
                // while the agent runs: what it is DOING is the useful part,
                // and the model text was squeezing it to an ellipsis on a
                // 3-agent screen ("Browser use · Cl…t 5 · 读取 iPho… · 0:49").
                // The model stays one tap away on the detail card, and the
                // finished row below still shows it — there the activity is
                // over and the space is free.
                Group {
                    if activity.isEmpty {
                        Text(AppLocalized("working…"))
                    } else {
                        SearchHighlightText(activity, blockId: block.id, field: .activity, messageId: searchMessageId)
                    }
                }
                .font(.system(size: 11)).foregroundStyle(ChatColors.secondaryText).lineLimit(1)
                if !clock.isEmpty {
                    Text(clock).font(.system(size: 11, design: .monospaced)).foregroundStyle(ChatColors.tertiaryText)
                        .fixedSize()
                }
            }
        case .finished(let status, let tier, _, let elapsed, _, let escalation, let background, _):
            // [T-helper-block-height] One line, like .starting and .running:
            // the block must not grow when the run finishes (the result
            // summary lives in the detail card / transcript, not here).
            // [T-agent-model-identity] Status, tier and elapsed are fixed;
            // the model text is the one flexible member and truncates in
            // the middle, so "Done · primary · … · 8s" always fits one line.
            HStack(spacing: 6) {
                SearchHighlightText(info.statusText, blockId: block.id, field: .activity, messageId: searchMessageId)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HelperBlockInfo.statusColor(status))
                    .fixedSize()
                // [T-sub-agents-badge] No agent chip here: the badge above
                // already names the agent for the whole card, and repeating it
                // after "Done" only crowded out the model name — which is the
                // one thing this line exists to show.
                if let tier = HelperBlockInfo.tierLabel(info.model, fallback: tier) {
                    Text(tier)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(ChatColors.secondaryBg)
                        .clipShape(Capsule())
                        .fixedSize()
                }
                if let model = info.model, let line = model.compactLine() {
                    Text(line)
                        .font(.system(size: 11))
                        .foregroundStyle(model.hasEffective ? ChatColors.secondaryText : ChatColors.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(-1)
                }
                if let elapsed {
                    Text(HelperBlockInfo.elapsedLabel(elapsed))
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(ChatColors.tertiaryText)
                        .fixedSize()
                }
                if escalation {
                    Image(systemName: "arrow.up.circle").font(.system(size: 11)).foregroundStyle(.orange)
                }
                if background {
                    Image(systemName: "arrow.turn.down.left").font(.system(size: 10)).foregroundStyle(ChatColors.tertiaryText)
                }
            }
        }
    }
}

// MARK: - Floating bar thumbnail (100×65)

struct HelperThumbnailView: View {
    @ObservedObject var block: AssistantBlock

    var body: some View {
        let info = HelperBlockInfo.parse(block)
        // [T-agent-model-identity] One extra 6 pt line — "tier · model" —
        // in every phase; the title gives up its second line to make room,
        // so the 100×65 frame never clips.
        let modelLine: String? = {
            var parts: [String] = []
            if let t = HelperBlockInfo.tierLabel(info.model, fallback: { if case .finished(_, let tier, _, _, _, _, _, _) = info.phase { return tier }; return nil }()) {
                parts.append(t)
            }
            // A long tier ("sub → primary") leaves less room: shorten the
            // model itself rather than let the whole line truncate mid-tier.
            let tierLen = parts.first?.count ?? 0
            if let m = info.model?.thumbnailLine(max: tierLen > 8 ? 11 : 16) { parts.append(m) }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }()
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Image(systemName: HelperAccent.glyph).font(.system(size: 7, weight: .bold))
                Text(AppLocalized("Agent")).font(.system(size: 6, weight: .bold))
            }
            .foregroundStyle(HelperAccent.color)
            Text(info.title).font(.system(size: 7, weight: .semibold)).foregroundStyle(.white)
                .lineLimit(modelLine == nil ? 2 : 1)
            Spacer(minLength: 0)
            switch info.phase {
            case .starting:
                Text(AppLocalized("starting")).font(.system(size: 6)).foregroundStyle(.white.opacity(0.7))
            case .running(let tool, let activity, let clock):
                if let tool {
                    HStack(spacing: 2) {
                        Image(systemName: HelperAccent.symbol(forTool: tool)).font(.system(size: 6, weight: .bold))
                        Text(HelperAccent.displayName(forTool: tool)).font(.system(size: 6, weight: .semibold))
                    }
                    .foregroundStyle(HelperAccent.color)
                    .lineLimit(1)
                }
                Text([activity, clock].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 6)).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
            case .finished(let status, _, _, let elapsed, _, _, _, _):
                Text([info.statusText, elapsed.map(HelperBlockInfo.elapsedLabel) ?? ""]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 6, weight: .semibold)).foregroundStyle(HelperBlockInfo.statusColor(status))
                    .lineLimit(1)
            }
            if let modelLine {
                // [T-subagent-ui-honesty] A pinned group that could not be
                // routed gets a glyph here: at 6 pt there is no room for words,
                // and the model name alone made an ignored pin look like a
                // working one. The detail sheet carries the sentence.
                HStack(spacing: 2) {
                    if info.model?.modelGroupUnavailable == true {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 6, weight: .bold))
                            .foregroundStyle(.yellow.opacity(0.9))
                    }
                    Text(modelLine)
                        .font(.system(size: 6, design: .monospaced))
                        .foregroundStyle(info.model?.hasEffective == true ? .white.opacity(0.85) : .white.opacity(0.6))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                    info.model?.modelGroupUnavailable == true
                        ? "\(modelLine) — " + AppLocalized("Pinned group unavailable — ran on the conversation's model")
                        : modelLine
                )
            }
        }
        .padding(5)
        .frame(width: 100, height: 65, alignment: .topLeading)
        .background(Color(white: 0.12))
    }
}

// MARK: - Tool live sheet content

// [T-agent-detail-card-container] Content of the tool sheet for an agent
// block — the SAME frame every other tool result gets (ToolLiveSheet nav bar
// + bottom bar) and the same card language inside: a title bar with its
// own background, a divider, and rounded, stroked content cards, exactly
// like fileEditorContent / browserContent. Cards, top to bottom:
//   1. header card — icon, task title, status · tier · elapsed in the bar;
//      a few key/value lines (model, times, delivery) in the body;
//   2. summary chips — tool calls and their outcome, turns, tokens, time left
//      of the budget ([T-subagent-detail-rich], SubAgentRunDetail.swift);
//   3. task card — what it was asked to do, and the context it was given,
//      each collapsed to a few lines;
//   4. current-tool card (running only) — the child's executing tool with
//      its icon, and what it is doing;
//   5. recent-tool-calls card — the last few calls with status and duration;
//   6. latest-screenshot card — the child's most recent browser/image
//      snapshot, when its session holds one;
//   7. latest-output card (running) / result card — what it last said, or
//      the deliverable, as Markdown;
//   8. actions card (running only) — a course correction, and Stop;
//   (the live conversation is reached from the sheet's top-right chat-bubble button).
// Used both for a delegate_task block reached inside ToolLiveSheet and for
// a tapped agent callback cell (synthetic block, see AgentCallbackDetailTarget).
struct HelperDetailCard: View {
    @ObservedObject var block: AssistantBlock
    @State private var latestImagePath: String?
    /// [T-subagent-detail-rich] What the child's session shows of the run;
    /// nil until that session has been read (and when there is none).
    @State private var digest: SubAgentRunDigest?
    @State private var clock = SubAgentRunClock()
    @State private var now = Date()

    private var childId: String? {
        block.helperChildSessionId
            ?? (AIChatViewModel.parseDelegateResult(block.content)?["child_session_id"] as? String)
    }

    var body: some View {
        let info = HelperBlockInfo.parse(block)
        let result = Self.resultText(block)
        let taskArgs = SubAgentTaskArgs.parse(block.toolInputArgs)
        let budget = budgetMinutes(taskArgs)
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                headerCard(info, args: taskArgs, budgetMinutes: budget)

                // [T-subagent-detail-rich] How much it has done, at a glance.
                let remaining: TimeInterval? = {
                    guard info.isRunning, let budget, let started = clock.startedAt else { return nil }
                    return SubAgentTimeBudget.remaining(budgetMinutes: budget, startedAt: started, now: now)
                }()
                if let digest, !digest.isEmpty || remaining != nil {
                    SubAgentStatChips(digest: digest, remaining: remaining,
                                      budgetMinutes: info.isRunning ? budget : nil)
                        .padding(.horizontal, 2)
                }

                if let taskArgs {
                    SubAgentTaskCard(args: taskArgs)
                }

                if case .running(let tool, let activity, _) = info.phase, tool != nil || !activity.isEmpty {
                    AgentDetailCard(title: AppLocalized("Current tool"),
                                    icon: tool.map(HelperAccent.symbol(forTool:)) ?? "wrench.and.screwdriver") {
                        VStack(alignment: .leading, spacing: 6) {
                            if let tool {
                                HStack(spacing: 6) {
                                    Image(systemName: HelperAccent.symbol(forTool: tool)).font(.system(size: 13, weight: .semibold))
                                    Text(HelperAccent.displayName(forTool: tool)).font(.system(size: 14, weight: .semibold))
                                }
                                .foregroundStyle(HelperAccent.color)
                            }
                            if !activity.isEmpty {
                                Text(activity).font(.system(size: 13)).foregroundStyle(Color(UIColor.label))
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }

                if let digest, digest.total > 0 {
                    SubAgentToolTimelineCard(digest: digest)
                }

                if let path = latestImagePath, let img = UIImage(contentsOfFile: path) {
                    AgentDetailCard(title: AppLocalized("Latest screenshot"), icon: "photo") {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(UIColor.separator).opacity(0.5), lineWidth: 0.5))
                    }
                }

                // [T-subagent-error-surface] The full error, for a run that
                // failed. The card upstairs has room only for the short kind;
                // this is where the actual message lives, which is what a
                // "why did it fail" question needs.
                if let detail = info.errorDetail, !detail.isEmpty {
                    AgentDetailCard(title: AppLocalized("Error"),
                                    icon: "exclamationmark.octagon") {
                        Text(detail)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(Color(UIColor.label))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                // [T-subagent-control-capsule] What the parent sent. Only
                // meaningful for a control call — a delegation's task text is
                // already the card's title.
                if let payload = HelperBlockInfo.controlPayload(block) {
                    AgentDetailCard(title: AppLocalized("Sent to the sub agent"),
                                    icon: "arrow.up.message") {
                        SelectableMarkdownView(markdown: payload)
                    }
                }

                let isFinished: Bool = { if case .finished = info.phase { return true }; return false }()
                // [T-subagent-detail-rich] While it runs the block carries a
                // progress line, not a message; what the sub agent last wrote
                // is in its own session.
                if !isFinished, (result ?? "").isEmpty, let latest = digest?.latestText {
                    AgentDetailCard(title: AppLocalized("Latest output"), icon: "text.bubble") {
                        SubAgentCollapsibleText(text: latest)
                    }
                }
                let resultTitle = isFinished ? AppLocalized("Result") : AppLocalized("Last message")
                // [T-subagent-no-deliverable-status] A sealed checkmark on the
                // Result card asserts "this is the delivered work". When the
                // card's own body says no deliverable was returned, that glyph
                // contradicts the text directly under it — the same mismatch
                // the status badge had. Use the warning glyph in that case.
                let resultIcon: String = {
                    guard isFinished else { return "text.bubble" }
                    return (result ?? "").isEmpty ? "exclamationmark.triangle" : "checkmark.seal"
                }()
                // [FIX-261105-01] A control call (status / steer / cancel /
                // resume) shows what came back. Its answer has no `result`
                // field, so the delegation card below said "No deliverable
                // was returned" over a real status answer (Windows 6c3fc1dc8).
                if let controlResult = HelperBlockInfo.controlResult(block) {
                    AgentDetailCard(title: AppLocalized("Result"), icon: "doc.text") {
                        Text(controlResult)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Color(UIColor.label))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else if isFinished || !(result ?? "").isEmpty {
                    AgentDetailCard(title: resultTitle, icon: resultIcon) {
                        if let result, !result.isEmpty {
                            SelectableMarkdownView(markdown: result)
                        } else {
                            Text(AppLocalized("No deliverable was returned"))
                                .font(.system(size: 13))
                                .foregroundStyle(Color(UIColor.secondaryLabel))
                        }
                    }
                }

                // [T-subagent-detail-rich] Steer or stop, only while there
                // is a run to act on.
                if info.isRunning, let childId {
                    SubAgentActionsCard(childSessionId: childId, canSteer: clock.jobIsLive)
                }

                // [T-agent-detail-buttons] The live conversation is reached
                // from the sheet's top-right chat-bubble button; no second
                // entry at the bottom.
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // [T-subagent-detail-rich] Read now, then every 3 s while it runs.
        //
        // A loop in the view's task, not a Timer held by the struct: this
        // view is rebuilt whenever the block changes, and a running block
        // changes every second (its clock). A `Timer.publish` property is
        // created anew with each rebuild and `onReceive` re-subscribes to the
        // new one, so a 3 s (before: 5 s) timer never lived long enough to
        // fire - seen on a device as a timeline frozen at the moment the card
        // was opened while "Current tool" moved on. The task belongs to the
        // view's identity and survives the rebuilds.
        .task(id: childId) {
            await loadChildFacts()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if Task.isCancelled { break }
                if HelperBlockInfo.parse(block).isRunning { await loadChildFacts() }
            }
        }
        // The run ending is a change of the block, not of the timer: read the
        // final figures once more so the chips and the timeline are complete.
        .onChange(of: info.isRunning) { running in
            if !running { Task { await loadChildFacts() } }
        }
    }

    /// The minutes the run was given: its own start record when the block
    /// holds one, else the delegation's argument clamped as the runner does.
    private func budgetMinutes(_ args: SubAgentTaskArgs?) -> Int? {
        let recorded: Int? = {
            guard let v = AIChatViewModel.parseDelegateResult(block.content)?["budget_minutes"] else { return nil }
            return (v as? Int) ?? (v as? Double).map { Int($0) }
        }()
        return SubAgentTimeBudget.minutes(recorded: recorded, requested: args?.maxMinutes, hasArgs: args != nil,
                                          defaultMinutes: AIChatViewModel.helperDefaultMinutes,
                                          maxMinutes: AIChatViewModel.helperMaxMinutes)
    }

    // MARK: Header card

    @ViewBuilder
    private func headerCard(_ info: HelperBlockInfo, args: SubAgentTaskArgs?, budgetMinutes: Int?) -> some View {
        let rows = metaRows(info, args: args, budgetMinutes: budgetMinutes)
        AgentDetailCard(title: info.title, icon: HelperAccent.icon, iconTint: HelperAccent.color,
                        trailing: { statusTrailing(info) },
                        bodyPadding: rows.isEmpty ? 0 : 12) {
            if !rows.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                        HStack(alignment: .top, spacing: 8) {
                            Text(r.0).font(.system(size: 12)).foregroundStyle(Color(UIColor.secondaryLabel))
                                .lineLimit(1).minimumScaleFactor(0.8)
                                .frame(width: 84, alignment: .leading)
                            Text(r.1).font(.system(size: 12, design: r.mono ? .monospaced : .default))
                                .foregroundStyle(Color(UIColor.label))
                                .textSelection(.enabled)
                            // [T-subagent-thinking-badge] Same pill the main
                            // conversation's nav bar puts beside its model, so
                            // "what reasoning is this running at" reads the same
                            // way in both places. Not tappable here: the level
                            // was decided when the run started and changing it
                            // now would not affect the run.
                            if let level = r.badge {
                                HStack(spacing: 2) {
                                    Image("ThinkingIcon")
                                        .resizable()
                                        .frame(width: 6, height: 6)
                                        .opacity(level.isEnabled ? 1.0 : 0.4)
                                    Text(level.displayName)
                                        .font(.system(size: 8, weight: .medium))
                                }
                                .foregroundStyle(ChatColors.secondaryText)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.10)))
                            }
                        }
                    }
                }
            }
        }
    }

    /// Status · tier · elapsed, right-aligned in the title bar.
    @ViewBuilder
    private func statusTrailing(_ info: HelperBlockInfo) -> some View {
        HStack(spacing: 6) {
            switch info.phase {
            case .starting:
                Text(AppLocalized("starting")).font(.system(size: 11, weight: .semibold)).foregroundStyle(HelperAccent.color)
            case .running(_, _, let clock):
                ReattachingSpinner(size: 11, lineWidth: 1.6, color: HelperAccent.color)
                Text(AppLocalized("running")).font(.system(size: 11, weight: .semibold)).foregroundStyle(HelperAccent.color)
                if !clock.isEmpty {
                    Text(clock).font(.system(size: 11, design: .monospaced)).foregroundStyle(Color(UIColor.tertiaryLabel))
                }
            case .finished(let status, let tier, _, let elapsed, _, _, _, _):
                Text(info.statusText)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HelperBlockInfo.statusColor(status))
                if let tier = HelperBlockInfo.tierLabel(info.model, fallback: tier) {
                    Text(tier)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(HelperAccent.color.opacity(0.15))
                        .foregroundStyle(HelperAccent.color)
                        .clipShape(Capsule())
                }
                if let elapsed {
                    Text(HelperBlockInfo.elapsedLabel(elapsed))
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(Color(UIColor.tertiaryLabel))
                }
            }
        }
    }

    /// Secondary facts, one short line each: model, tools, turns, tokens,
    /// escalation, delivery. Nothing here competes with the result.
    private func metaRows(_ info: HelperBlockInfo, args: SubAgentTaskArgs?,
                          budgetMinutes: Int?) -> [(String, String, mono: Bool, badge: ThinkingLevel?)] {
        var rows: [(String, String, mono: Bool, badge: ThinkingLevel?)] = []
        // [T-subagent-callback-visible] Lead with WHAT this was and WHICH run
        // it belongs to. A transcript can hold several reports from several
        // agents; without these two the cards are indistinguishable once the
        // conversation has scrolled on.
        let payload = AIChatViewModel.parseDelegateResult(block.content)
        if let kind = payload?["callback_kind"] as? String {
            let label: String
            switch kind {
            case "progress": label = AppLocalized("Progress report")
            case "expiring": label = AppLocalized("Time warning")
            case "interrupted": label = AppLocalized("Interrupted")
            case "finished": label = AppLocalized("Final result")
            case "scheduled": label = AppLocalized("Scheduled run")
            default: label = kind
            }
            rows.append((AppLocalized("Interaction"), label, mono: false, badge: nil))
        }
        if let job = payload?["job_id"] as? String, !job.isEmpty {
            rows.append((AppLocalized("Job"), String(job.prefix(8)), mono: true, badge: nil))
        }
        // [T-subagent-thinking-badge] The level this run actually used rides
        // the model row as a pill rather than taking a row of its own: it
        // qualifies the model, the way the main conversation's nav bar shows
        // it beside the model name.
        let ranAt: ThinkingLevel? = (payload?["thinking_level"] as? String)
            .flatMap { ThinkingLevel.parse($0) }
            .flatMap { $0.isEnabled ? $0 : nil }
        rows.append(contentsOf: Self.modelRows(info, thinking: ranAt))
        // [T-subagent-detail-rich] When it ran, as far as the app remembers
        // (the registry is in memory; after a restart only the elapsed time
        // in the title bar is left).
        if let started = clock.startedAt {
            rows.append((AppLocalized("Started"), Self.clockFormatter.string(from: started), mono: true, badge: nil))
        }
        if let finished = clock.finishedAt, !info.isRunning {
            rows.append((AppLocalized("Finished"), Self.clockFormatter.string(from: finished), mono: true, badge: nil))
        }
        if let budgetMinutes {
            rows.append((AppLocalized("Time budget"),
                         String(format: AppLocalized("%lld min"), budgetMinutes), mono: false, badge: nil))
        }
        var deliveryShown = false
        if case .finished(_, _, _, _, _, let escalation, let background, _) = info.phase {
            if escalation { rows.append((AppLocalized("Escalation"), AppLocalized("The agent asked for a stronger model"), mono: false, badge: nil)) }
            if background {
                rows.append((AppLocalized("Delivery"), AppLocalized("Result posted as a new message"), mono: false, badge: nil))
                deliveryShown = true
            }
        }
        // How the result comes back and whether it reports on the way, as the
        // delegation asked. Background is the runner's default.
        if let args {
            if !deliveryShown {
                rows.append((AppLocalized("Delivery"),
                             args.wait == true ? AppLocalized("The conversation waits for the result")
                                               : AppLocalized("Result arrives as a new message"),
                             mono: false, badge: nil))
            }
            if let level = args.progressReport, level != "none" {
                rows.append((AppLocalized("Progress report"),
                             level == "frequent" ? AppLocalized("Frequent (every 15 s when something changed)")
                                                 : AppLocalized("Moderate (every 60 s)"),
                             mono: false, badge: nil))
            }
        }
        if let summary = Self.runSummary(block) {
            // The chips and the timeline already show tools / turns / tokens
            // from the child's session; the payload's own line is the
            // fallback for a run whose session could not be read.
            let chipsCoverIt = !(digest?.isEmpty ?? true)
            for part in summary.components(separatedBy: " · ") {
                let t = part.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("tools ") { if !chipsCoverIt { rows.append((AppLocalized("Tools"), String(t.dropFirst(6)), mono: true, badge: nil)) } }
                else if t.hasPrefix("turns ") { if !chipsCoverIt { rows.append((AppLocalized("Turns"), String(t.dropFirst(6)), mono: true, badge: nil)) } }
                else if t.hasPrefix("tokens ") { if !chipsCoverIt { rows.append((AppLocalized("Tokens"), String(t.dropFirst(7)), mono: true, badge: nil)) } }
                else if !t.isEmpty { rows.append((AppLocalized("Summary"), t, mono: false, badge: nil)) }
            }
        }
        return rows
    }

    /// [T-agent-model-identity] The three identity facts, one row each, in
    /// full — this is the only surface with room to spell them out:
    ///   Model tier      primary            /  sub → primary
    ///   Resolved model  Anthropic (53) · Claude Sonnet 5 (claude-sonnet-5)
    ///   Effective model claude-sonnet-5 · same as resolved · from response
    ///   Fallback        Anthropic (53) · Claude Sonnet 5 → OpenRouter · Sonnet 5
    /// A pre-identity payload (only `model_used`) still shows its one line.
    static func modelRows(_ info: HelperBlockInfo,
                          thinking: ThinkingLevel? = nil) -> [(String, String, mono: Bool, badge: ThinkingLevel?)] {
        var rows: [(String, String, mono: Bool, badge: ThinkingLevel?)] = []
        guard let model = info.model else {
            if case .finished(_, let tier, let used, _, _, _, _, _) = info.phase {
                if let tier { rows.append((AppLocalized("Model tier"), tier, mono: true, badge: nil)) }
                if let used, !used.isEmpty { rows.append((AppLocalized("Model"), used, mono: false, badge: nil)) }
            }
            return rows
        }
        if let tier = HelperBlockInfo.tierLabel(model, fallback: nil) {
            rows.append((AppLocalized("Model tier"), tier, mono: true, badge: nil))
        }
        // [T-subagent-model-strategy] Two lines, in the order a person asks
        // the question: WHAT WAS IT TOLD TO USE, then WHAT DID IT ACTUALLY RUN
        // ON. This replaces "Resolved model" / "Effective model", which named
        // two stages of our own resolution pipeline and asked the reader to
        // compare them — including a "same as resolved" note that only meant
        // "nothing went wrong", and a from-response/from-request provenance
        // tag that is a detail of how we learned the model, not something the
        // reader has any use for.
        if let strategy = model.strategyLabel {
            rows.append((AppLocalized("Model strategy"), strategy, mono: false, badge: nil))
        }
        if let actual = model.actualModelLabel {
            rows.append((AppLocalized("Actual model"), actual, mono: false, badge: thinking))
        } else {
            // Nothing has served a turn yet, and no strategy entry to name.
            rows.append((AppLocalized("Actual model"),
                         info.isRunning ? AppLocalized("Starting…") : AppLocalized("Not reported"),
                         mono: false, badge: thinking))
        }
        // The exceptions stay visible — these are the cases where the model
        // that ran is NOT the one the strategy picked, which is exactly when a
        // reader needs to be told rather than left to compare two ids.
        if model.entryFellBack, let to = model.effectiveLabel {
            rows.append((AppLocalized("Switched"),
                         String(format: AppLocalized("Fell back to %@"), to), mono: false, badge: nil))
        }
        // [T-subagent-ui-honesty] The pin did not apply. Stated as its own row
        // rather than folded into "Resolved model", because the resolved model
        // IS the parent's — the surprising part is not which model ran but that
        // the user's choice was silently dropped.
        if model.modelGroupUnavailable {
            rows.append((AppLocalized("Model group"),
                         AppLocalized("Pinned group unavailable — ran on the conversation's model"),
                         mono: false, badge: nil))
        }
        return rows
    }

    /// 24-hour clock time, locale-pinned (a bare "HH:mm:ss" still follows a
    /// 12-hour region setting).
    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    // MARK: Child session facts

    /// [T-subagent-detail-rich] Everything the card reads from the child's
    /// session: the run digest (tool calls, turns, tokens, latest text), the
    /// run's clock, and its most recent browser / image snapshot. Loads the
    /// child VM the way the transcript page does, so it works after a restart
    /// too.
    @MainActor
    private func loadChildFacts() async {
        now = Date()
        clock = SubAgentRunClock.read(childSessionId: childId, block: block)
        guard let childId else { latestImagePath = nil; digest = nil; return }
        // [T-vmcache-pools] Still the child pool: opening a child to read a
        // thumbnail must not move it into the user's own budget.
        let (vm, fresh) = ViewModelCache.shared.getOrCreate(for: childId, kind: .child)
        if fresh || vm.messages.isEmpty { await vm.loadSession() }
        let read = SubAgentRunDigest.make(child: vm)
        if read != digest { digest = read }
        for msg in vm.messages.reversed() where msg.role == .assistant {
            for b in msg.blocks.reversed() {
                if let path = b.imageFilePath, !path.isEmpty, FileManager.default.fileExists(atPath: path) {
                    latestImagePath = path
                    return
                }
            }
        }
        latestImagePath = nil
    }

    // MARK: Payload helpers

    /// The agent's final text (or, for a progress payload, its last message).
    static func resultText(_ block: AssistantBlock) -> String? {
        guard let obj = AIChatViewModel.parseDelegateResult(block.content) else {
            let c = block.content.trimmingCharacters(in: .whitespacesAndNewlines)
            return c.hasPrefix("◐") ? nil : c
        }
        return (obj["result"] as? String) ?? (obj["last_message"] as? String) ?? (obj["detail"] as? String)
    }

    /// "Summary: …" run line with its label stripped, when the payload has one.
    static func runSummary(_ block: AssistantBlock) -> String? {
        guard let s = AIChatViewModel.parseDelegateResult(block.content)?["summary"] as? String,
              !s.isEmpty else { return nil }
        return s.hasPrefix("Summary: ") ? String(s.dropFirst(9)) : s
    }
}

/// The card container shared by the agent detail: title bar (icon + title +
/// trailing) on its own background, divider, body — same colours, radius and
/// stroke as ToolLiveSheet.fileEditorContent.
struct AgentDetailCard<Trailing: View, Content: View>: View {
    let title: String
    let icon: String
    var iconTint: Color = Color(UIColor.secondaryLabel)
    var trailing: () -> Trailing
    var bodyPadding: CGFloat = 12
    @ViewBuilder var content: () -> Content

    init(title: String, icon: String, iconTint: Color = Color(UIColor.secondaryLabel),
         @ViewBuilder trailing: @escaping () -> Trailing,
         bodyPadding: CGFloat = 12,
         @ViewBuilder content: @escaping () -> Content) {
        self.title = title; self.icon = icon; self.iconTint = iconTint
        self.trailing = trailing; self.bodyPadding = bodyPadding; self.content = content
    }

    private static var barBg: Color { Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.13, alpha: 1) : UIColor(white: 0.92, alpha: 1) }) }
    private static var cardBg: Color { Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.10, alpha: 1) : UIColor(white: 0.94, alpha: 1) }) }
    private static var stroke: Color { Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.25, alpha: 1) : UIColor(white: 0.82, alpha: 1) }) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .foregroundStyle(iconTint)
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color(UIColor.label))
                    .lineLimit(1)
                Spacer(minLength: 6)
                trailing()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Self.barBg)

            if bodyPadding > 0 {
                Divider()
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(bodyPadding)
            }
        }
        .background(Self.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Self.stroke, lineWidth: 0.5))
    }
}

extension AgentDetailCard where Trailing == EmptyView {
    init(title: String, icon: String, iconTint: Color = Color(UIColor.secondaryLabel),
         bodyPadding: CGFloat = 12,
         @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, icon: icon, iconTint: iconTint, trailing: { EmptyView() },
                  bodyPadding: bodyPadding, content: content)
    }
}

struct ReattachingSpinner: View {
    var size: CGFloat = 14
    var lineWidth: CGFloat = 2
    var color: Color = .accentColor

    var body: some View {
        TimelineView(.animation) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let angle = t.truncatingRemainder(dividingBy: 1.0) * 360
            Circle()
                .trim(from: 0, to: 0.72)
                .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(angle))
                .frame(width: size, height: size)
        }
        .accessibilityLabel(AppLocalized("running"))
    }
}
