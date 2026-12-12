import Foundation
import Combine

private let logger = AppLogger(category: "HelperRunner")

// [T-p1-delegate-task] The `delegate_task` tool: the model autonomously hands
// a self-contained task to a helper (sub-agent) that runs its own agent loop
// in a HIDDEN child session, concurrently with the parent, and returns the
// helper's final answer as this tool call's result.
//
// Design v4 §4/§6. P1 = wait mode only: the parent turn blocks on the child
// loop, so the "completion hook" is simply the tool_result — no injection
// into the parent, no queue race. `wait: false` (background mode via
// AgentJobRegistry `then: .followUpParent`) is P2.
//
// Why a pure Tool Call and not a CLI (design v4 §4.5): the run needs the
// parent VM reference to suspend reactively, shares in-process state with
// the capsule / sheet UI, and Stop must reach the child VM's `cancel()`
// directly rather than hunting a pid inside iSH.

/// Set on a child (helper) view model before its first turn. Its presence is
/// what every helper-specific branch in AIChatViewModel keys off.
struct HelperConfig {
    let parentSessionId: String
    let parentToolUseId: String
    let jobId: String
    /// Hard cap on the child's agent-loop turns (design §4.3: 25).
    let maxTurns: Int
    let title: String
    let modelOrigin: HelperModelOrigin
    /// [T-sub-agents-v1] Which sub agent definition this run uses. Snapshotted
    /// at start: deleting or renaming the definition mid-run must not change
    /// what an in-flight job reports.
    var subAgentId: String = SubAgentDefinition.builtInId
    var subAgentName: String = ""
    /// Standing instructions from that definition, appended to the child brief.
    var subAgentInstructions: String = ""
    /// [FEAT-261028-04] The run's wall-clock budget in minutes, stated in the
    /// child's system prompt.
    var budgetMinutes: Int = AIChatViewModel.helperDefaultMinutes
}

extension AIChatViewModel {

    enum HelperWrapUpReason { case turns, budget }

    /// Extra seconds a helper gets after its budget expires to answer the
    /// wrap-up prompt before it is cancelled outright.
    static let helperWrapUpGraceSeconds: TimeInterval = SubAgentBudgetClock.wrapUpGrace

    /// [T-subagent-thinking-inherit] Give the child session a thinking level.
    ///
    /// Every request reads its level from
    /// `ProviderConfigStore.inferenceConfig(for: sessionId)?.thinkingLevel ?? .off`
    /// (see AIChatViewModel+Fallback). A session gets that config written when
    /// the user picks a model or group in `SessionModelPicker`, or when
    /// `loadSession` applies a group default — both UI paths. A CHILD session is
    /// created straight from `ChatStore.createSession` here and touched by
    /// neither, so it had no config at all and every sub agent request went out
    /// at `.off`, however the group was configured. That is the reported
    /// symptom: the group says "high", the API log shows no reasoning effort.
    ///
    /// Two sources, matching where the child's MODEL came from:
    ///
    ///   * A definition that pins a Model Group → that group's
    ///     `defaultThinkingLevel`. The user configured the group the sub agent
    ///     runs on, so its default is the one that applies.
    ///   * Auto / inherited → the PARENT session's level, so a delegation made
    ///     from a high-effort conversation reasons like the conversation it came
    ///     from. Falls back to the resolved group's default when the parent has
    ///     no config of its own.
    ///
    /// Clamped to the resolved entry's `effectiveMaxThinkingLevel`, exactly as
    /// the send path clamps it — a group default of `xhigh` inherited onto a
    /// member that tops out at `high` would 400 otherwise
    /// ([T-fallback-thinking-preclamp] covers the same trap on fallback).
    ///
    /// Writes nothing when the resolved level is `.off`, so a run that should
    /// not think stays byte-identical to before this change.
    /// Returns the level it applied, or nil when reasoning stays off — so the
    /// delegation payload can report what actually took effect instead of
    /// re-deriving the precedence chain and risking the two disagreeing.
    @discardableResult
    static func seedChildThinkingLevel(childId: String,
                                       parentSessionId: String?,
                                       resolution: HelperModelResolution,
                                       subAgent: SubAgentDefinition? = nil) -> ThinkingLevel? {
        let store = ProviderConfigStore.shared

        /// The group the child actually runs on, when it runs on one.
        let resolvedGroup: ModelGroup? = {
            if case .group(let gid, _) = resolution.source { return store.group(for: gid) }
            return nil
        }()

        var level: ThinkingLevel = {
            // [T-subagent-thinking-override] The definition's own setting wins
            // over everything below it. It is the most specific statement of
            // intent available — the user chose it for THIS sub agent, knowing
            // which group it runs on — so it overrides the group default the
            // same way a session-level pick does, and it beats inheriting the
            // parent conversation's level too. nil means "not set", which is
            // every definition until the user picks one, and leaves the
            // existing precedence untouched.
            if let override = subAgent?.thinkingLevelOverride { return override }
            // Pinned: the group's own default is the configured intent.
            if resolution.origin == .pinned, let g = resolvedGroup, let lvl = g.defaultThinkingLevel {
                return lvl
            }
            // Otherwise follow the parent conversation, then the group default.
            if let parentSessionId, let cfg = store.inferenceConfig(for: parentSessionId) {
                return cfg.thinkingLevel
            }
            return resolvedGroup?.defaultThinkingLevel ?? .off
        }()

        level = min(level, resolution.entry.effectiveMaxThinkingLevel)
        guard level.isEnabled else { return nil }

        var cfg = store.inferenceConfig(for: childId) ?? SessionInferenceConfig()
        cfg.thinkingLevel = level
        store.setInferenceConfig(cfg, for: childId)
        logger.info("[subagent_task] child \(childId.prefix(8)) thinking=\(level.rawValue) (origin=\(resolution.origin.rawValue) override=\(subAgent?.thinkingLevelOverride?.rawValue ?? "none"))")
        return level
    }

    /// [T-agent-wrapup-turn] The "time's up, write it up" message.
    static func helperWrapUpPrompt(reason: HelperWrapUpReason) -> String {
        let why = reason == .turns
            ? "You have used all of your tool rounds."
            : "Your time budget is up."
        return """
        [\(why) Tools are no longer available for this turn.]
        Write your final answer NOW from what you already have. It must contain the complete deliverable itself — the full report, document, list or answer the task asked for — not a description of what you did, not a pointer to a file, not a request for more time. Mark anything you could not verify as unverified. This message is returned to the parent agent verbatim.
        """
    }

    /// [FEAT-261028-04] The child's own time warning, sent with the parent's
    /// `expiring` callback. Tools still work; the point is to put what it has
    /// on record before a wrap-up turn may take them away.
    static func helperBudgetWarningNotice(timeLeft: TimeInterval) -> String {
        "[Time check: about \(SubAgentBudgetClock.clock(timeLeft)) of your time budget left. The delegating agent may extend it. "
            + "Until it does, write down the findings and partial results you have so far, so nothing is lost if the wrap-up turn comes next, then carry on.]"
    }

    /// [FEAT-261028-04] Told to the child when the parent extends a run that
    /// was not wrapping up yet.
    static func helperBudgetExtendedNotice(added: Int, total: Int) -> String {
        "[Time budget extended by \(added) min by the delegating agent (now \(total) min in total). Carry on with the task.]"
    }

    /// [FEAT-261028-04] Delivered as a steer when the extension comes after
    /// the wrap-up was asked for: it reaches the child even when the
    /// tool-less wrap-up turn has already answered, and keeps its loop going.
    static func helperBudgetRevivedNotice(added: Int, total: Int) -> String {
        "Your time budget was extended by \(added) min (now \(total) min in total). If you were asked to wrap up, that is taken back: your tools are available again. "
            + "Continue the task from where you stopped, then finish with the complete deliverable."
    }

    /// [FIX-261102-13] The child's first message when the parent sends it on
    /// after its time ran out.
    static func helperContinueNotice(message: String?, minutes: Int) -> String {
        let head = "[The delegating agent received what you had when your time ran out and is sending you on, with a new time budget of \(minutes) min. Your tools are available again and the tool results above stand. A command you were running when the time ran out may have been stopped part way: check before relying on it or repeating anything with side effects.]"
        if let message = message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
            return head + "\n" + message
        }
        return head + "\nContinue the task from where you stopped, then finish with the complete deliverable."
    }

    /// [FEAT-261102-03] The child's first message when the parent gives it
    /// more to do after it answered. Its last run ended cleanly, so nothing
    /// was cut part way, but what it had open may have gone with that run.
    static func helperFollowUpNotice(message: String, minutes: Int) -> String {
        "[The delegating agent read the result you finished with and is sending you on, with a new time budget of \(minutes) min. Your tools are available again and the tool results above stand. Browser tabs and shell processes from your last run may be gone: reopen or re-run what you need rather than assume they are still open.]\n"
            + message.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// [FEAT-261028-04] What the parent can do about an `expiring` callback.
    static func expiringOptions(jobId: String, extendableMinutes: Int) -> String {
        var lines: [String] = []
        if extendableMinutes > 0 {
            lines.append("Extend: call subagent_task with action=\"extend\", job_id=\"\(jobId)\" and minutes (1-\(extendableMinutes)) if the work so far shows it is worth more time.")
        } else {
            lines.append("It cannot be extended any further (the total budget is capped at \(SubAgentBudgetClock.maxTotalMinutes) min and \(SubAgentBudgetClock.maxExtensions) extensions).")
        }
        lines.append("Let it finish: do nothing. When the time is up it gets one turn without tools to write its deliverable. A model call already under way that has written nothing about \(Int(SubAgentBudgetClock.wrapUpToolPatience)) s later is stopped, and the app returns the progress so far in its place; a reply that has started writing, and the wrap-up turn itself, get up to \(Int(SubAgentBudgetClock.wrapUpGrace)) s. The result arrives as a finished callback.")
        if extendableMinutes > 0 {
            lines.append("Not sure whether it is worth the time and tokens? Ask the user with user_ask (e.g. extend by N min / let it wrap up), then extend or leave it according to the answer. An extension still works during the wrap-up grace.")
        }
        if extendableMinutes > 0 {
            lines.append("Too late is not lost: once it is cut off, extend is refused, but its progress comes back on time and action=resume with its child_session_id continues it.")
        }
        lines.append("Reply briefly or not at all; do not re-delegate or poll because of this message.")
        return lines.joined(separator: "\n")
    }

    /// What the parent reads when the child really ended without any text
    /// (cancelled mid-tool, crashed, or cut off after the grace period).
    static func emptyResultNote(status: String) -> String {
        "(the agent ended with status \(status) before writing a final answer; there is no deliverable — re-delegate with a narrower task or a larger budget rather than reading its transcript)"
    }

    /// [T-subagent-no-deliverable-status] The wire status for "the loop ended
    /// cleanly but produced nothing".
    ///
    /// A sub agent that exhausts its turns, or is cut off after the wrap-up
    /// grace period, still leaves the loop with `completed` — nothing threw and
    /// nothing was cancelled. Reporting that as `completed` made the parent
    /// bubble render a green check, "Done", the model name and the elapsed
    /// time, while the result body right below it said there was no
    /// deliverable. The two halves of the same card contradicted each other,
    /// and the reading a user takes from a green check is that the work landed.
    ///
    /// This is deliberately a distinct status rather than reusing `failed`:
    /// nothing malfunctioned. The run happened, cost real tokens and time, and
    /// its transcript is intact — it just did not produce the thing it was
    /// asked for. `failed` would misdescribe that (and reads as "retry the same
    /// thing"), while `completed` overclaims. The actionable advice differs
    /// too: the fix here is a narrower task or a bigger budget, which is
    /// exactly what `emptyResultNote` already tells the model.
    nonisolated static let noDeliverableStatus = "no_deliverable"

    /// [T-subagent-error-surface] A few words naming WHY a run failed, from the
    /// child's error text.
    ///
    /// The card has room for a label, not a stack trace, and "Failed" alone
    /// gives the user nothing to act on — a rate limit, a dead network and a
    /// context overflow need three different responses. Attribution is
    /// best-effort: anything unrecognised keeps the generic label rather than
    /// inventing a category, and the full text is carried separately for the
    /// detail sheet.
    nonisolated static func errorKind(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let s = raw.lowercased()
        // Ordered most-specific first: an overload response also contains
        // "429"-adjacent wording on some providers, and a context error often
        // mentions "token" which the quota branch would otherwise claim.
        if s.contains("context") && (s.contains("length") || s.contains("window") || s.contains("too long")) {
            return AppLocalized("Context limit")
        }
        if s.contains("rate limit") || s.contains("429") || s.contains("too many requests") {
            return AppLocalized("Rate limited")
        }
        if s.contains("quota") || s.contains("insufficient") || s.contains("credit") || s.contains("billing") {
            return AppLocalized("Quota exhausted")
        }
        if s.contains("overload") || s.contains("529") || s.contains("503") || s.contains("unavailable") {
            return AppLocalized("Provider overloaded")
        }
        if s.contains("timed out") || s.contains("timeout") { return AppLocalized("Timed out") }
        if s.contains("unauthor") || s.contains("401") || s.contains("403")
            || s.contains("api key") || s.contains("credential") {
            return AppLocalized("Auth failed")
        }
        if s.contains("offline") || s.contains("network") || s.contains("connection")
            || s.contains("host") || s.contains("internet") {
            return AppLocalized("Network error")
        }
        if s.contains("cancel") { return AppLocalized("Cancelled") }
        return nil
    }

    /// Whether a finished run actually produced a deliverable.
    ///
    /// The single place this judgement is made, so the wait-mode payload, the
    /// background completion payload and the registry state can never disagree
    /// about it. Only a run that ended cleanly is reclassified: a `cancelled`
    /// / `timeout` / `failed` run already reports a non-success status, and
    /// relabelling those would lose the reason it ended.
    /// `nonisolated` because it is pure string logic over its two arguments and
    /// is called from both the main-actor runner and `AgentCallback`'s
    /// nonisolated `syntheticBlock()`.
    nonisolated static func resolvedStatus(_ status: String, result: String) -> String {
        guard status == "completed" else { return status }
        // [T-subagent-termination] The labelled earlier line that
        // `lastAssistantText` falls back to is not a deliverable either: it
        // used to make a run with no final answer report `completed`.
        return isFinalAnswer(result) ? status : noDeliverableStatus
    }

    /// The status a finished run reports, in the wait-mode payload, the
    /// background payload and the job state alike.
    ///
    /// [FEAT-261028-04] A run whose time ran out reports `timeout` whatever
    /// its loop said. A wrap-up turn that ended inside the grace without an
    /// answer used to come back `done` / `no_deliverable` with
    /// `termination_reason=timeout` underneath - three words for one ending.
    static func reportedStatus(_ loopStatus: String, result: String,
                               termination: SubAgentTermination) -> String {
        if termination.reason == .timeout { return "timeout" }
        let status = resolvedStatus(loopStatus, result: result)
        // A clean loop exit whose last turn was not an answer (narration
        // before a tool call, then nothing) is not a delivered result either.
        if status == "completed", termination.reason != .completed { return noDeliverableStatus }
        return status
    }

    /// Wait until the child stops processing, or `seconds` pass. True = idle.
    static func awaitChildIdle(_ child: AIChatViewModel, seconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while child.isProcessing, Date() < deadline {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return !child.isProcessing
    }

    /// [FIX-261102-13] Seconds a cut child gets to end its turn before its run
    /// is reported anyway. Not the grace: the result is due now, and a tool
    /// that ignores the stop holds nothing back.
    static let helperCutSettleSeconds: TimeInterval = 5

    /// [FIX-261102-13] Wait for a cut child's loop to return, within reason.
    @discardableResult
    static func awaitChildSettled(_ child: AIChatViewModel) async -> Bool {
        let deadline = Date().addingTimeInterval(helperCutSettleSeconds)
        func stopping() -> Bool {
            SubAgentTerminationRules.stillStopping(activeLoops: child.helperActiveLoops, isProcessing: child.isProcessing)
        }
        while stopping(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return !stopping()
    }

    /// [FIX-261102-13] Stop the child for time, unless an extension got in
    /// first. `helperStoppedForTimeout` goes up before cancel(): its
    /// userDidCancel must not read as a user Stop.
    static func cutChildForBudget(job: AgentJob, child: AIChatViewModel, childId: String, why: String) -> Bool {
        guard job.budgetClock?.markCut() == true else { return false }
        logger.warning("[delegate_task] TIMEOUT after \(job.budgetClock?.totalMinutes ?? 0)m \(why) — cutting child \(childId.prefix(8))")
        child.helperStoppedForTimeout = true
        child.cancel()
        return true
    }

    /// [FIX-261102-13] The wrap-up patience is over. A tool still running gets
    /// the stop, then the next round is the wrap-up. A model call from before
    /// the deadline is not waited for: it can use up the whole grace and leave
    /// nothing. True when the child was cut, which costs any reasoning under way.
    static func patienceOver(job: AgentJob, child: AIChatViewModel, childId: String) -> Bool {
        logger.warning("[delegate_task] child \(childId.prefix(8)) patience over awaitingModel=\(child.helperAwaitingModel)")
        child.helperToolStopForBudget = true
        child.stopCurrentCommand()
        guard SubAgentBudgetClock.cutsModelWait(.stopTool, awaitingModel: child.helperAwaitingModel) else { return false }
        return cutChildForBudget(job: job, child: child, childId: childId, why: "(model call still open)")
    }

    /// Seconds a running tool gets to return on its own after the budget
    /// expires before it is interrupted so the wrap-up turn can start.
    static let helperWrapUpToolPatience: TimeInterval = SubAgentBudgetClock.wrapUpToolPatience

    /// True for a helper (child) vm.
    var isHelper: Bool { helperConfig != nil }

    /// [T-p2-shared-workspace] The session whose `/var/minis` bucket this vm's
    /// shell and file tools operate in. A helper works in its PARENT's
    /// workspace — it shares the
    /// parent's files — so what it writes is what the parent (and the user)
    /// can read. Its transcript, media rows and job identity stay its own.
    var fsSessionId: String? { helperConfig?.parentSessionId ?? sessionId }

    // MARK: - Limits (design §4.3, all enforced in code, not prompt)

    /**
     * [T-subagent-turn-parity] Tool-round ceiling for a child, matched to the
     * main chat's own cap (`AIChatViewModel.maxAgentTurns`).
     *
     * Was 25. In the field that proved too tight for the work children are
     * actually given: testers hit it repeatedly, and 13 of 14 recorded child
     * sessions ended at exactly the cap rather than because the task was done.
     * A child asked to survey something and then write the deliverable spent
     * its rounds on the survey and had none left to produce the artifact.
     *
     * There is no principled reason for a delegated task to get 8x fewer
     * rounds than the same work done inline in the parent conversation, so the
     * two ceilings are now the same number. The minutes budget is what actually
     * bounds a runaway child and is unchanged; this cap is the backstop.
     */
    static let helperMaxTurns = maxAgentTurns

    /**
     * [T-subagent-turn-countdown] How many rounds before the cliff the child is
     * warned that its tool budget is nearly gone.
     *
     * The cap itself is deliberate (design §4.3) and unchanged. What was
     * missing is any FEEDBACK on the way to it: the child is told "you have at
     * most N tool rounds" once, in the system prompt, then has to count its own
     * turns across a long run — which models reliably fail to do. The reported
     * symptom is the consequence: a child spends its budget investigating and
     * first learns it is out of rounds on the wrap-up turn, when tools are
     * already gone and it can no longer write the file it was asked to produce.
     *
     * 3 leaves room to act: one round to close out the current thread, one to
     * write the artifact, one spare — still before the tools-withdrawn turn.
     */
    static let turnWarningLead = 3

    /**
     * [T-subagent-turn-countdown] The nudge injected at `turnWarningLead`
     * rounds remaining.
     *
     * Deliberately NOT the wrap-up text: tools still work here, and the point
     * is to spend the remainder finishing rather than investigating. States the
     * number because that is exactly the fact the child cannot derive itself.
     */
    static func turnBudgetWarning(remaining: Int) -> String {
        "[Budget check: \(remaining) tool \(remaining == 1 ? "round" : "rounds") left before tools are withdrawn.] "
            + "Stop investigating now and spend what is left on finishing: if the task asked you to write a file or produce an artifact, do it in the next round, then write your final answer. "
            + "Remember the final message must contain the complete deliverable itself, not a pointer to it."
    }
    static let helperMaxPerAssistantTurn = 3
    /// [T-sub-agents-queue] Marker put into a queued delegation's args so the
    /// re-entry knows the per-turn allowance has already been served.
    static let queuedReentryKey = "__from_queue"

    /// [T-subagent-steer-continues-loop] Restarts an idle child's loop so the
    /// pending steer is delivered. Deliberately says nothing itself: the loop
    /// prepends the actual correction at the top of the turn it starts, and a
    /// second instruction here would compete with it.
    static let steerNudgePrompt =
        "The delegating agent has sent you a course correction. Read it and continue."
    nonisolated static let helperDefaultMinutes = 10
    static let helperMaxMinutes = 60

    // MARK: - Tool entry point

    /// Execute one `delegate_task` call. Returns the tool_result text and a
    /// success flag; the caller writes them into the parent block.
    func executeDelegateTask(args: [String: Any],
                             toolUseId: String,
                             msgIdx: Int,
                             blockIdx: Int) async -> (output: String, success: Bool) {
        // ── Argument parsing ─────────────────────────────────────────────
        let title = ToolTitleReminder.title(in: args)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let task = (args["task"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let context = (args["context"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // [T-sub-agents-v1] Which named sub agent runs this task. Omitted = the
        // built-in general one. The model no longer chooses a model tier: the
        // sub agent's own definition decides (pinned group, or inherit).
        let requestedAgentName = (args["agent"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedMinutes = (args["max_minutes"] as? Int)
            ?? (args["max_minutes"] as? Double).map(Int.init)
            ?? Self.helperDefaultMinutes
        let minutes = max(1, min(Self.helperMaxMinutes, requestedMinutes))
        // [T-p2-background-default] Background is the default;
        // wait=true is the opt-in for "the next
        // step needs this result before anything else".
        let wait = (args["wait"] as? Bool) ?? false
        // [T-p2-progress-report] Mid-run reporting level (background mode only).
        let progressLevel: String = {
            let raw = ((args["progress_report"] as? String) ?? "none").lowercased()
            return ["none", "frequent", "moderate"].contains(raw) ? raw : "none"
        }()

        func reject(_ reason: String, _ detail: String) -> (String, Bool) {
            let json = Self.jsonString(["ok": false, "status": "rejected", "reason": reason, "detail": detail])
            logger.warning("[delegate_task] REJECTED \(reason): \(detail)")
            writeParentBlock(msgIdx: msgIdx, blockIdx: blockIdx, content: json)
            return (json, false)
        }

        guard !task.isEmpty else { return reject("empty_task", "`task` is required and must describe the whole job.") }
        guard !isHelper else {
            return reject("depth_limit", "Helpers cannot delegate further (max delegation depth is 1). Do the work yourself.")
        }
        guard remoteDeviceId == nil, let parentSid = sessionId else {
            return reject("no_parent_session", "This session cannot spawn helpers.")
        }
        // [T-sub-agents-queue] Position of this call among the delegations of
        // THIS assistant message. The dispatcher runs them concurrently, so
        // this is the only stable place to count. Past the per-turn allowance
        // the call is QUEUED, not refused: the queue exists precisely so extra
        // delegations start as slots free, and refusing them here made a model
        // that fanned out five tasks in one turn see two of them come back
        // "rejected" while three ran — the case the queue was built for.
        // A delegation coming back from the queue has already served the
        // per-turn allowance — it waited for a slot, which is what the
        // allowance exists to enforce. Re-applying the positional test would
        // send it straight back to the queue it just left.
        let fromQueue = (args[Self.queuedReentryKey] as? Bool) == true
        var overTurnAllowance = false
        if !fromQueue, msgIdx < messages.count {
            let delegateBlocks = messages[msgIdx].blocks.enumerated().filter {
                if case .delegateTool = $0.element.kind { return true }
                return false
            }
            if let myPos = delegateBlocks.firstIndex(where: { $0.offset == blockIdx }) {
                overTurnAllowance = myPos >= Self.helperMaxPerAssistantTurn
            }
        }
        let registry = AgentJobRegistry.shared
        // [T-sub-agents-queue] All slots busy: queue instead of rejecting, and
        // return at once. Suspending here would hold the whole assistant turn
        // open (the dispatcher waits for every tool call in a turn), so the
        // sub agents that DID start could not report back either. The queued
        // one starts by itself when a slot frees and reports through the same
        // callback, so the model does not have to remember to re-delegate.
        // [T-limits-per-parent] The slots are this conversation's own
        // (`maxChildJobsPerParent`); other conversations' sub agents do not
        // count. A start coming back from the queue already holds a
        // reservation under this tool_use id, so it is not counted against
        // itself.
        if overTurnAllowance || !registry.canStartChildJob(parent: parentSid, excludingReservation: toolUseId) {
            let queued = registry.enqueueDelegation(
                .init(parentSessionId: parentSid, args: args, toolUseId: toolUseId))
            guard queued else {
                return reject("helper_limit",
                              "This conversation already has \(AgentJobRegistry.maxChildJobsPerParent) sub agents running and \(AgentJobRegistry.maxQueuedDelegationsPerParent) more queued. Wait for some to finish, then delegate this task again — it was NOT queued.")
            }
            let json = Self.jsonString([
                "ok": true, "status": "queued",
                "queued_behind": registry.runningChildJobCount(parent: parentSid) + registry.queuedCount(parent: parentSid) - 1,
                "detail": overTurnAllowance
                    ? "More than \(Self.helperMaxPerAssistantTurn) delegations in one turn. This task is QUEUED and will start automatically as slots free; its result arrives as a new message like any other. Do not re-delegate it."
                    : "All \(AgentJobRegistry.maxChildJobsPerParent) sub agent slots of this conversation are busy. This task is QUEUED and will start automatically when one frees; its result arrives as a new message like any other. Do not re-delegate it.",
            ])
            writeParentBlock(msgIdx: msgIdx, blockIdx: blockIdx, content: json)
            logger.info("[subagent_task] QUEUED tool=\(toolUseId.prefix(12)) behind \(registry.runningChildJobCount(parent: parentSid)) running in \(parentSid.prefix(8))")
            return (json, true)
        }
        // [T-limits-per-parent] Hold the slot from admission until the job is
        // running: everything between here and `markRunning` awaits, and the
        // other delegations of this turn run concurrently - without the
        // reservation each of them could see the same free slot. Released
        // right after `markRunning`, and by this defer on every earlier exit.
        registry.reserveChildStart(key: toolUseId, parent: parentSid)
        defer { registry.releaseChildStart(key: toolUseId) }
        // Resolved before the model, because a pinned Model Group on the
        // definition overrides the requested tier.
        let roster = SubAgentStore.shared.subAgents
        guard let subAgent = SubAgentRoster.resolve(name: requestedAgentName, in: roster) else {
            let known = roster.map(\.name).joined(separator: ", ")
            return reject("unknown_agent", "No sub agent named \"\(requestedAgentName ?? "")\". Available: \(known). Omit `agent` to use the general one.")
        }
        // [T-sub-agents-v1] Only consulted when the definition pins no group.
        let modelChoice = SubAgentModelChoice.parse(args["model_choice"] as? String)
        guard let resolution = SubAgentModelResolver.resolve(subAgent: subAgent, parent: self,
                                                            choice: modelChoice) else {
            return reject("no_model", "No model is configured for a helper to run on.")
        }

        // ── Child session ────────────────────────────────────────────────
        let displayTitle = title.isEmpty ? String(task.prefix(40)) : title
        let session = await ChatStore.shared.createSession(
            modelId: resolution.entry.model.id,
            title: AgentJobRegistry.childSessionTitle(displayTitle, subAgentName: subAgent.isBuiltIn ? nil : subAgent.name),
            source: sessionSource,
            parentSessionId: parentSid,
            parentToolUseId: toolUseId
        )
        let childId = session.id
        ProviderConfigStore.shared.setBinding(
            SessionModelBinding(sessionId: childId, primarySource: resolution.source), for: childId)
        let appliedThinking = Self.seedChildThinkingLevel(
            childId: childId, parentSessionId: parentSid,
            resolution: resolution, subAgent: subAgent)

        // wait=true: the result is this tool call's return value, nothing to
        // inject. wait=false: the registry's `then` posts the structured
        // result into the parent as a new turn through component A.
        let job = registry.register(title: displayTitle, origin: .tool, trigger: .immediate,
                                    target: .childOfCurrent(parentSessionId: parentSid, parentToolUseId: toolUseId),
                                    prompt: task, then: wait ? AgentJobThen.none : .followUpParent(template: nil))
        // A failed start must not ALSO report back through `then`.
        // (set below only after the child actually started)
        job.modelOrigin = resolution.origin.rawValue
        job.subAgentName = subAgent.name
        job.progressLevel = progressLevel
        // [T-agent-model-identity] tier requested/used + the resolved entry;
        // the effective half fills in from the child's loop as it runs.
        job.modelIdentity = HelperModelIdentity.make(resolution: resolution)

        // ── Child VM ─────────────────────────────────────────────────────
        // [T-vmcache-pools] Children live in their own LRU pool so a fan-out
        // cannot evict the conversations the user is actually working in.
        let (child, _) = ViewModelCache.shared.getOrCreate(for: childId, kind: .child)
        await child.loadSession()
        child.sessionSource = sessionSource
        child.helperConfig = HelperConfig(parentSessionId: parentSid, parentToolUseId: toolUseId,
                                          jobId: job.id, maxTurns: Self.helperMaxTurns,
                                          title: displayTitle, modelOrigin: resolution.origin,
                                          subAgentId: subAgent.id,
                                          subAgentName: subAgent.name,
                                          subAgentInstructions: subAgent.instructions)
        child.helperConfig?.budgetMinutes = minutes
        // [FIX-261107-23] Now that it is a helper, its /var/minis is the
        // parent's sandbox: loadSession mounted the child's own folders.
        child.mountMinis(for: childId)
        // No long-term memory for helpers (design §4.3 drops memory_write;
        // flipping the session toggle drops both tools AND the memory
        // injection so prompt and tool list stay consistent — see report).
        child.memoryEnabled = false
        child.suppressGeneralCompletionNotification = true
        // Shared browser: same tab set as the parent (T-p2-shared-workspace).
        child.browserTabPool = browserTabPool

        if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
            messages[msgIdx].blocks[blockIdx].helperChildSessionId = childId
            messages[msgIdx].blocks[blockIdx].helperModel = job.modelIdentity
            if messages[msgIdx].blocks[blockIdx].toolSummary?.isEmpty ?? true {
                messages[msgIdx].blocks[blockIdx].toolSummary = displayTitle
            }
        }

        var prompt = task
        if !context.isEmpty { prompt += "\n\n--- Context from the delegating agent ---\n" + context }

        let startedAt = Date()
        logger.info("[delegate_task] START job=\(job.id.prefix(8)) child=\(childId.prefix(8)) parent=\(parentSid.prefix(8)) model_origin=\(resolution.origin.rawValue) model=\(resolution.modelLabel) budget=\(minutes)m")
        writeParentBlock(msgIdx: msgIdx, blockIdx: blockIdx,
                         content: Self.progressLine(title: displayTitle, tool: "", status: AppLocalized("starting"), elapsed: 0))

        child.helperStallCount = 0   // [FIX-261107-22]
        child.helperStallHintSent = false
        child.helperStoppedForTimeout = false   // [T-subagent-timeout-reason] fresh run
        let outcome = child.submitProgrammaticPrompt(prompt, origin: .job(jobId: job.id), silent: true)
        guard outcome == .sent else {
            job.then = .none
            registry.finish(job.id, state: .failed, result: nil)
            return reject("child_start_failed", "The helper session did not start (\(String(describing: outcome))).")
        }
        registry.markRunning(job.id, sessionId: childId)
        registry.releaseChildStart(key: toolUseId)   // [T-limits-per-parent] counted as running now
        // [T-subagent-termination] `running` until an ending path replaces it;
        // still `running` later with no live run reads as `interrupted`.
        SubAgentTerminationStore.shared.begin(sessionId: childId, jobId: job.id, parentSessionId: parentSid,
                                              budgetMinutes: minutes)
        // [FEAT-261028-04] The budget clock lives on the job from the start,
        // so a conversion to background keeps it instead of starting afresh.
        job.budgetClock = SubAgentBudgetClock(minutes: minutes, startedAt: startedAt)
        // [T-sub-agents-badge] Name the agent only now that it is confirmed
        // running. Before this point the card's badge stays the generic
        // "Agent": while a delegation is still starting there is nothing
        // meaningful to name yet, and a name that appears and then changes
        // reads as a glitch.
        if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
            messages[msgIdx].blocks[blockIdx].helperAgentName = subAgent.name
        }

        // ── Background mode (P2): return now, report back later ──────────
        if !wait {
            return startBackgroundHelper(job: job, child: child, childId: childId, toolUseId: toolUseId,
                                         resolution: resolution, modelOrigin: resolution.origin, minutes: minutes,
                                         title: displayTitle, startedAt: startedAt,
                                         msgIdx: msgIdx, blockIdx: blockIdx, converted: false)
        }

        // ── Wait mode: poll until done / timeout / parent cancel / user follow-up ──
        // One polling loop instead of racing tasks: every 500ms it mirrors
        // the child's activity into the parent block, honours the budget, and
        // — new — converts to background the moment the USER sends a
        // follow-up in the parent (a queued prompt that is not a job result):
        // the tool returns `running` so the parent can answer the user now,
        // and the helper's result arrives later as its own message.
        var finalStatus = "completed"
        var tick = 0
        waitLoop: while child.isProcessing {
            if Task.isCancelled {
                // [T-stop-scope] "Stop Current Turn Only" ends the turn but
                // keeps sub agents — including this one, which the turn was
                // merely waiting on. Same conversion as a user follow-up
                // (below): the tool returns `running`, the turn stops, and the
                // result arrives later as its own message. The cancelled Task
                // is not inherited: startBackgroundHelper starts unstructured
                // Tasks only.
                if stopKeepsBackgroundWork {
                    logger.info("[delegate_task] turn-only stop while waiting — converting job \(job.id.prefix(8)) to background")
                    job.then = .followUpParent(template: nil)
                    return startBackgroundHelper(job: job, child: child, childId: childId, toolUseId: toolUseId,
                                                 resolution: resolution, modelOrigin: resolution.origin, minutes: minutes,
                                                 title: displayTitle, startedAt: startedAt,
                                                 msgIdx: msgIdx, blockIdx: blockIdx, converted: true,
                                                 convertedByStop: true)
                }
                break                                           // full Stop → cascade below
            }
            // [T-agent-wrapup-turn] Budget over: first ask for the
            // deliverable (one tool-less turn), cancel only if that does not
            // land within the grace period. [FEAT-261028-04] Driven by the
            // job's clock, which the parent can extend.
            switch job.budgetClock?.tick(now: Date()) ?? .none {
            case .warn:
                // [FEAT-261028-04] The parent is blocked inside this call and
                // cannot read a callback until it returns. Return now, with
                // the warning as the result, and let the run go on in the
                // background: the parent can extend it at once, and the final
                // result still arrives as a finished callback.
                logger.info("[delegate_task] budget nearly over while waiting — converting job \(job.id.prefix(8)) to background with the time warning")
                job.then = .followUpParent(template: nil)
                child.helperBudgetNotice = Self.helperBudgetWarningNotice(
                    timeLeft: job.budgetClock?.timeLeft(now: Date()) ?? 0)
                return startBackgroundHelper(job: job, child: child, childId: childId, toolUseId: toolUseId,
                                             resolution: resolution, modelOrigin: resolution.origin, minutes: minutes,
                                             title: displayTitle, startedAt: startedAt,
                                             msgIdx: msgIdx, blockIdx: blockIdx, converted: true,
                                             convertedForExpiring: true)
            case .askWrapUp:
                child.helperWrapUpRequested = true
                logger.warning("[delegate_task] budget over after \(job.budgetClock?.totalMinutes ?? minutes)m — asking child \(childId.prefix(8)) to wrap up")
            case .stopTool:
                // Blocked inside one long tool call: stop the tool (not the
                // run) so the wrap-up turn can start.
                if Self.patienceOver(job: job, child: child, childId: childId) {
                    finalStatus = "timeout"
                    break waitLoop
                }
            case .cancel:
                if Self.cutChildForBudget(job: job, child: child, childId: childId, why: "(+grace)") {
                    finalStatus = "timeout"
                    break waitLoop
                }
            case .none:
                break
            }
            if promptQueue.contains(where: { !$0.deferUntilIdle }) {
                logger.info("[delegate_task] user follow-up queued while waiting — converting job \(job.id.prefix(8)) to background")
                job.then = .followUpParent(template: nil)
                return startBackgroundHelper(job: job, child: child, childId: childId, toolUseId: toolUseId,
                                             resolution: resolution, modelOrigin: resolution.origin, minutes: minutes,
                                             title: displayTitle, startedAt: startedAt,
                                             msgIdx: msgIdx, blockIdx: blockIdx, converted: true)
            }
            tick += 1
            if tick % 2 == 0 {
                syncHelperModel(job: job, child: child, toolUseId: toolUseId)
                reattachHelperBlock(toolUseId: toolUseId, childId: childId, agentName: job.subAgentName)
                let info = SessionActivityTracker.shared.sessionToolInfo[childId]
                writeParentBlock(msgIdx: msgIdx, blockIdx: blockIdx,
                                 content: Self.progressLine(title: displayTitle,
                                                            tool: info?.toolName ?? "",
                                                            status: info?.toolStatus ?? "",
                                                            elapsed: Date().timeIntervalSince(startedAt)))
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        if Task.isCancelled, child.isProcessing {
            child.cancel()
        }
        if finalStatus == "timeout" { await Self.awaitChildSettled(child) }   // [FIX-261102-13]
        // Let the child's cancel path flip isProcessing before reading results.
        var settle = 0
        while child.isProcessing, settle < 20 { try? await Task.sleep(nanoseconds: 100_000_000); settle += 1 }

        // [T-subagent-error-surface] Read once, here: the payload below needs
        // both the raw text (for the detail sheet) and its classification (for
        // the card), and `errorMessage` can be cleared by a later turn.
        let childError = child.errorMessage
        if finalStatus == "completed" {
            // [T-stop-scope-finished-child] A "Stop Current Turn Only" keeps
            // sub agents: when this child finished inside the poll's sleep and
            // the turn-only Stop landed in the same window, the loop exited on
            // !isProcessing without reaching the conversion above. The cancelled
            // turn alone must not then label a completed child "cancelled"
            // (registry .cancelled, ok:false, result dropped); only a full Stop
            // or the child's own cancel does.
            let stoppedByParent = Task.isCancelled && !stopKeepsBackgroundWork
            if child.userDidCancel || stoppedByParent { finalStatus = "cancelled" }
            else if childError != nil { finalStatus = "failed" }
        }
        let elapsed = Date().timeIntervalSince(startedAt)
        let resultText = await AgentJobRegistry.lastAssistantText(sessionId: childId) ?? ""
        let raws = await ChatStore.shared.loadMessages(sessionId: childId)
        let turns = raws.filter { $0.role == .assistant }.count
        let escalationRequested = resultText.contains("[ESCALATE]")

        // [T-subagent-no-deliverable-status] Reclassify a clean exit that wrote
        // nothing BEFORE the state and the payload are derived, so the registry
        // state, `ok` and `status` all describe the same outcome. Computed off
        // the pre-reclassification status so the note keeps naming the real
        // loop state ("completed") rather than the label we show for it.
        // [T-subagent-termination] Name the ending and store it on the child.
        let termination = Self.recordHelperTermination(
            child: child, childId: childId, jobId: job.id, parentSessionId: parentSid,
            loopStatus: finalStatus,
            budgetExpired: job.budgetClock?.isWrappingUp == true || child.helperWrapUpRequested,
            spentMinutes: job.budgetClock?.lifetimeMinutes,
            resultText: resultText, delivery: .inline)
        let reportedStatus = Self.reportedStatus(finalStatus, result: resultText, termination: termination)
        let jobState: AgentJobState = switch reportedStatus {
        case "completed": .done
        case "cancelled": .cancelled
        case "timeout": .timeout
        default: .failed
        }
        registry.finish(job.id, state: jobState, result: resultText)
        // finish() merged the child's last served turn into the identity.
        syncHelperModel(job: job, child: child, toolUseId: toolUseId)

        var payload: [String: Any] = [
            "ok": reportedStatus == "completed",
            "status": reportedStatus,
            "result": Self.helperResultText(resultText, termination: termination),
            "model_used": resolution.modelLabel,
            "model_origin": resolution.origin.rawValue,
            "agent": subAgent.name,
            // [T-subagent-thinking-override] The level this run actually used,
            // reported by the seeder rather than re-derived here.
            "thinking_level": appliedThinking?.rawValue ?? NSNull(),
            // [T-sub-agents-v1] Only present when it is true, so an ordinary
            // result is byte-identical to before this feature.
            "model_group_unavailable": resolution.modelGroupUnavailable ? true : NSNull(),
            "escalation_requested": escalationRequested,
            // [T-subagent-error-surface] Why it failed, in two forms: a short
            // label the card can show, and the raw text for the detail sheet.
            "error_kind": Self.errorKind(childError) ?? NSNull(),
            "error_detail": childError ?? NSNull(),
            "turns": turns,
            "elapsed_s": Int(elapsed),
            "child_session_id": childId,
            "job_id": job.id,
            "summary": Self.runSummaryLine(child: child),
        ]
        if let identity = job.modelIdentity {
            payload.merge(identity.payload()) { _, new in new }
        }
        payload.merge(termination.payload()) { _, new in new }
        let json = Self.jsonString(payload)
        logger.info("[delegate_task] END job=\(job.id.prefix(8)) status=\(finalStatus) turns=\(turns) elapsed=\(Int(elapsed))s result=\(resultText.count)ch")
        writeParentBlock(msgIdx: msgIdx, blockIdx: blockIdx, content: json)
        return (json, finalStatus == "completed")
    }

    // MARK: - agent_status tool (T-p2-background-default)

    /// Let the parent model look at (or cancel) its delegated agents without
    /// waiting for the completion message. Scope: jobs whose target parent is
    /// this session.
    func executeAgentStatus(args: [String: Any]) -> (output: String, success: Bool) {
        guard let sid = sessionId else { return (Self.jsonString(["ok": false, "error": "no_session"]), false) }
        let registry = AgentJobRegistry.shared
        let action = ((args["action"] as? String) ?? "status").lowercased()
        let jobIdArg = (args["job_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var jobs = registry.list().filter { $0.target.parentSessionId == sid }
        if let jid = jobIdArg, !jid.isEmpty {
            jobs = jobs.filter { $0.id == jid || $0.id.hasPrefix(jid) }
            // [FEAT-261028-04] An interrupted run is still found by its id.
            let isInterrupted = action == "status" && Self.interruptedChildren(in: self).contains { c in
                c.childId.hasPrefix(jid)
                    || (SubAgentTerminationStore.shared.record(for: c.childId)?.jobId.hasPrefix(jid) ?? false)
            }
            if jobs.isEmpty, !isInterrupted {
                return (Self.jsonString(["ok": false, "error": "job_not_found", "job_id": jid]), false)
            }
        }
        if action == "cancel" {
            guard let jid = jobIdArg, !jid.isEmpty else {
                return (Self.jsonString(["ok": false, "error": "job_id_required_for_cancel"]), false)
            }
            for job in jobs where job.state == .running || job.state == .pending {
                registry.cancel(jobId: job.id, reason: "subagent_task cancel by parent model")
            }
        }
        // [FEAT-261028-04] Give a running sub agent more time.
        if action == "extend" {
            guard let jid = jobIdArg, !jid.isEmpty else {
                return (Self.jsonString(["ok": false, "error": "job_id_required_for_extend"]), false)
            }
            guard let job = jobs.first else {
                return (Self.jsonString(["ok": false, "error": "job_not_found", "job_id": jid]), false)
            }
            return extendAgent(job: job, args: args)
        }
        // [T-sub-agents-steer] Queue a course correction into a running sub
        // agent without stopping it. The message is read at the child's next
        // loop boundary, so an in-flight tool call finishes first and the work
        // done so far is kept — the whole reason to steer rather than cancel.
        if action == "steer" {
            guard let jid = jobIdArg, !jid.isEmpty else {
                return (Self.jsonString(["ok": false, "error": "job_id_required_for_steer"]), false)
            }
            let message = (args["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !message.isEmpty else {
                return (Self.jsonString(["ok": false, "error": "message_required_for_steer"]), false)
            }
            guard let job = jobs.first else {
                return (Self.jsonString(["ok": false, "error": "job_not_found", "job_id": jid]), false)
            }
            // Rejected rather than queued once the run is over: a steer that
            // cannot change anything must say so, not look accepted.
            guard job.state == .running || job.state == .pending else {
                return (Self.jsonString([
                    "ok": false, "status": "rejected", "job_id": job.id,
                    "reason": "already_finished", "state": job.state.rawValue,
                    "detail": "That sub agent has already finished — its result stands. Delegate a new task instead.",
                ]), false)
            }
            guard let cid = job.runSessionId, let child = ViewModelCache.shared.get(for: cid) else {
                return (Self.jsonString([
                    "ok": false, "status": "rejected", "job_id": job.id,
                    "reason": "child_not_running",
                    "detail": "That sub agent has no live session to steer.",
                ]), false)
            }
            child.pendingSteerMessages.append(message)
            // [T-subagent-steer-continues-loop] If the child's loop is between
            // turns right now, nothing is left to consume the steer — it would
            // sit in the queue until the run ended and then be reported as a
            // missed correction. Nudge the loop so it takes the turn that
            // delivers it, the same way a queued user prompt restarts an idle
            // conversation.
            if !child.isProcessing {
                logger.info("[subagent_task] steer arrived while child \(cid.prefix(8)) was idle — nudging its loop")
                _ = child.submitProgrammaticPrompt(Self.steerNudgePrompt,
                                                   origin: .job(jobId: job.id), silent: true)
            }
            logger.info("[subagent_task] steer queued job=\(job.id.prefix(8)) child=\(cid.prefix(8)) chars=\(message.count)")
            return (Self.jsonString([
                "ok": true, "status": "queued", "job_id": job.id,
                "agent": job.subAgentName ?? NSNull(),
                "detail": "Queued. The sub agent reads it at its next turn; a tool call already running is not interrupted. It may finish before consuming it.",
            ]), true)
        }
        let queuedWaiting = registry.queuedCount(parent: sid)
        // [FEAT-261028-04] Runs a restart cut off: no job backs them, so they
        // are listed from the transcript and their termination record.
        let interrupted: [[String: Any]] = Self.interruptedChildren(in: self).compactMap { c in
            let t = SubAgentTerminationStore.shared.record(for: c.childId)
            if let jid = jobIdArg, !jid.isEmpty, !(t?.jobId.hasPrefix(jid) ?? false), !c.childId.hasPrefix(jid) { return nil }
            return [
                "job_id": t?.jobId ?? NSNull(),
                "title": c.title,
                "state": "interrupted",
                "agent": c.agent ?? NSNull(),
                "child_session_id": c.childId,
                "max_minutes": t?.budgetMinutes ?? c.argsMinutes ?? NSNull(),
                "note": "Cut off when the app was closed. Resume it with action=resume and this child_session_id if it is still needed, or leave it.",
            ]
        }
        let entries: [[String: Any]] = jobs.map { job in
            var d: [String: Any] = [
                "job_id": job.id,
                "title": job.title,
                "state": job.state.rawValue,
                "model_origin": job.modelOrigin ?? NSNull(),
                "agent": job.subAgentName ?? NSNull(),
                "elapsed_s": Int(job.elapsed ?? 0),
                "child_session_id": job.runSessionId ?? NSNull(),
                "delivery": job.then == .none ? "tool_result" : "new_message_when_done",
            ]
            // [T-sub-agents-steer] Only present when something went unread, so
            // its absence is not a claim that a steer landed.
            if !job.missedSteers.isEmpty {
                d["missed_steer"] = job.missedSteers
                d["missed_steer_note"] = "The run ended before reading these — the result does not reflect them."
            }
            if let cid = job.runSessionId, job.state == .running,
               let vm = ViewModelCache.shared.get(for: cid) {
                job.modelIdentity?.merge(vm.lastEffectiveModel)
            }
            if let identity = job.modelIdentity {
                d["tier_requested"] = identity.tierRequested ?? NSNull()
                d["model_resolved"] = identity.resolvedLabel ?? NSNull()
                d["model_effective"] = identity.effectiveModel ?? NSNull()
            }
            // [FEAT-261028-04] The budget as it stands, so the parent can
            // judge an extension without waiting for the warning.
            if job.state == .running, let clock = job.budgetClock {
                d["max_minutes"] = clock.totalMinutes
                d["time_left_s"] = Int(clock.timeLeft(now: Date()).rounded())
                d["extensions"] = clock.extensions
                d["wrapping_up"] = clock.isWrappingUp
            }
            if let cid = job.runSessionId, let info = SessionActivityTracker.shared.sessionToolInfo[cid],
               job.state == .running {
                d["current_tool"] = info.toolName
                d["current_status"] = String(info.toolStatus.prefix(120))
                d["loop_iteration"] = info.loopIteration
            }
            if job.state != .running && job.state != .pending, let r = job.resultText {
                d["result"] = String(r.prefix(2000))
            }
            return d
        }
        let out: [String: Any] = [
            "ok": true,
            "action": action,
            "count": entries.count + interrupted.count,
            "agents": entries + interrupted,
            // [T-sub-agents-queue] Waiting for a slot, not yet a job — so they
            // have no entry above. Reported so the model can see that work it
            // delegated is still coming and must not be delegated again.
            "queued": queuedWaiting,
            "note": "Running agents deliver their final result automatically as a new message in this conversation; you do not need to poll for it."
                + (queuedWaiting > 0 ? " \(queuedWaiting) more are queued and will start as slots free — do not re-delegate them." : ""),
        ]
        return (Self.jsonString(out), true)
    }

    // MARK: - Background mode (T-p2-background-helper)

    /// The parent turn ends immediately; the child keeps running. Completion
    /// is closed by the registry (loop-end observer or the watcher below),
    /// which runs `then: .followUpParent` → `submitProgrammaticPrompt` into
    /// the parent. If the parent is mid-turn at that moment the prompt is
    /// queued and drained by its epilogue or by P0's idle-drain rescue — the
    /// exact race the schedule design's §2.4.1 was written for.
    private func startBackgroundHelper(job: AgentJob, child: AIChatViewModel, childId: String,
                                       toolUseId: String, resolution: HelperModelResolution,
                                       modelOrigin: HelperModelOrigin, minutes: Int, title: String,
                                       startedAt: Date, msgIdx: Int, blockIdx: Int,
                                       converted: Bool,
                                       convertedByStop: Bool = false,
                                       convertedForExpiring: Bool = false) -> (output: String, success: Bool) {
        let registry = AgentJobRegistry.shared
        // [FEAT-261028-04] A conversion keeps the clock the wait loop ran;
        // a fresh background start (or a resume) starts one here.
        if job.budgetClock == nil {
            job.budgetClock = SubAgentBudgetClock(minutes: minutes, startedAt: startedAt)
        }

        // Live mirror of the child's activity into the parent block, keyed by
        // tool_use id so it survives the parent's later turns and reloads.
        let mirror = Task { @MainActor [weak self] in
            while !Task.isCancelled, child.isProcessing {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                // Re-check AFTER the sleep: the completion hook cancels this
                // task and writes the final JSON while we may be asleep — a
                // write here would overwrite it with a stale progress line
                // (device run 19:41: cancelled block still read "running").
                guard !Task.isCancelled, child.isProcessing, let self else { return }
                self.syncHelperModel(job: job, child: child, toolUseId: toolUseId)
                self.reattachHelperBlock(toolUseId: toolUseId, childId: childId, agentName: job.subAgentName)
                let info = SessionActivityTracker.shared.sessionToolInfo[childId]
                job.summaryLine = Self.runSummaryLine(child: child)
                self.writeParentBlock(toolUseId: toolUseId,
                                      content: Self.progressLine(title: title,
                                                                 tool: info?.toolName ?? "",
                                                                 status: info?.toolStatus ?? AppLocalized("running in background"),
                                                                 elapsed: Date().timeIntervalSince(startedAt)),
                                      status: .running)
            }
        }

        // Final JSON into the parent block once the job closes, whichever
        // path closes it. Located by tool_use id — the block index is not
        // stable across a reload.
        job.completionHook = { [weak self] finished in
            mirror.cancel()
            finished.summaryLine = Self.runSummaryLine(child: child)
            guard let self else { return }
            // finish() already merged the child's last served turn.
            self.syncHelperModel(job: finished, child: child, toolUseId: toolUseId)
            let result = finished.resultText ?? ""
            // [T-subagent-no-deliverable-status] Same reclassification as the
            // wait-mode path above — a background run that ends `done` with no
            // text is the SAME outcome and must not report a green "Done"
            // either. Kept as one shared helper so the two paths cannot drift.
            let loopStatus = finished.state == .done ? "completed" : finished.state.rawValue
            // [T-subagent-termination] Recorded before `finish()` runs the
            // callback, so the delivery state starts at `pending` and the
            // callback text can use the same termination note.
            let termination = Self.recordHelperTermination(
                child: child, childId: childId, jobId: finished.id,
                parentSessionId: finished.target.parentSessionId,
                loopStatus: loopStatus,
                budgetExpired: finished.budgetClock?.isWrappingUp == true || child.helperWrapUpRequested,
                spentMinutes: finished.budgetClock?.lifetimeMinutes,
                resultText: result, delivery: .pending)
            let reportedStatus = Self.reportedStatus(loopStatus, result: result, termination: termination)
            // [FEAT-261028-04] The job state the finished callback carries
            // says the same thing: `timeout`, not `done`.
            if reportedStatus == "timeout" { finished.reclassifyFinished(as: .timeout) }
            // A time warning still queued in the parent is moot now.
            if let pending = finished.pendingExpiringPromptId,
               self.promptQueue.contains(where: { $0.id == pending }) {
                self.removeQueuedPrompt(id: pending)
            }
            finished.pendingExpiringPromptId = nil
            var payload: [String: Any] = [
                "ok": reportedStatus == "completed",
                // [T-sub-agents-resume] Only present when it is true, so an
                // uninterrupted run's payload is unchanged.
                "resumed": finished.wasResumed ? true : NSNull(),
                "resumed_note": finished.wasResumed
                    ? "This run was interrupted and resumed; its tool context was lost at that point, and the elapsed/turn counts cover only the resumed part. Verify anything that depended on a page or process staying open."
                    : NSNull(),
                "status": reportedStatus,
                "result": Self.helperResultText(result, termination: termination),
                "model_used": resolution.modelLabel,
                "model_origin": resolution.origin.rawValue,
                // Read off the job rather than the definition: this closure
                // outlives the call, and the definition may have been renamed
                // or deleted by the time the run finishes.
                "agent": finished.subAgentName ?? NSNull(),
                "model_group_unavailable": resolution.modelGroupUnavailable ? true : NSNull(),
                "escalation_requested": result.contains("[ESCALATE]"),
                // [T-subagent-thinking-override] Read back from the child's own
                // config rather than threaded through: this closure outlives the
                // call, and the config is where the level actually lives.
                "thinking_level": ProviderConfigStore.shared
                    .inferenceConfig(for: childId)?.thinkingLevel.rawValue ?? NSNull(),
                // [T-subagent-error-surface] Same two fields as the wait-mode
                // payload. Read from the child here rather than captured
                // earlier: this hook runs when the run ends, which is the
                // moment the error is actually known.
                "error_kind": Self.errorKind(child.errorMessage) ?? NSNull(),
                "error_detail": child.errorMessage ?? NSNull(),
                "elapsed_s": Int(finished.elapsed ?? 0),
                "child_session_id": childId,
                "job_id": finished.id,
                "delivered_as": "new turn in this conversation",
                "summary": finished.summaryLine ?? "",
            ]
            if let identity = finished.modelIdentity {
                payload.merge(identity.payload()) { _, new in new }
            }
            payload.merge(termination.payload()) { _, new in new }
            if let options = Self.continueOptions(termination) { payload["options"] = options }   // [FIX-261102-13]
            let finalStatus: ToolBlockStatus = switch finished.state {
            case .done: .success
            case .cancelled: .cancelled
            case .timeout: .failed(message: AppLocalized("Timed out"))
            default: .failed(message: AppLocalized("Failed"))
            }
            let finalJSON = Self.jsonString(payload)
            // [FEAT-261102-03] A run that went on leaves the earlier result as
            // the parent has it; this run's result is its finished callback.
            if let kept = finished.keptParentResult {
                self.writeParentBlock(toolUseId: toolUseId, content: kept.content, status: kept.status)
            } else {
                self.writeParentBlock(toolUseId: toolUseId, content: finalJSON, status: finalStatus)
                self.persistFinalDelegateResult(toolUseId: toolUseId, content: finalJSON, status: finalStatus)
            }
            logger.info("[delegate_task] BACKGROUND END job=\(finished.id.prefix(8)) state=\(finished.state.rawValue)")
        }

        // Budget + watcher. `job.task` is cancelled by markFinished, so the
        // watcher dies with the job. [FEAT-261028-04] One poll over the job's
        // budget clock instead of a single fixed sleep, so an extension moves
        // the deadline and the warning goes out shortly before it.
        job.task = Task { @MainActor [weak self] in
            var cancelledForTimeout = false
            // Current value first: the child can fail between `.sent` and
            // this task starting.
            watch: while child.isProcessing, !Task.isCancelled {
                switch job.budgetClock?.tick(now: Date()) ?? .none {
                case .warn:
                    self?.deliverExpiringWarning(job: job, child: child, childId: childId, title: title)
                case .askWrapUp:
                    // [T-agent-wrapup-turn] Ask for the deliverable first;
                    // cancel only if the wrap-up turn does not finish within
                    // the grace.
                    child.helperWrapUpRequested = true
                    logger.warning("[delegate_task] BACKGROUND budget over after \(job.budgetClock?.totalMinutes ?? minutes)m — asking child \(childId.prefix(8)) to wrap up")
                case .stopTool:
                    if Self.patienceOver(job: job, child: child, childId: childId) {
                        cancelledForTimeout = true
                    }
                case .cancel:
                    if Self.cutChildForBudget(job: job, child: child, childId: childId, why: "(+grace)") {
                        cancelledForTimeout = true
                    }
                case .none:
                    break
                }
                if cancelledForTimeout {
                    // [T-sub-agents-busy] Bounded wait: a child that does not
                    // settle must not pin the job to `running` for the life of
                    // the process (and the composer to Stop with it).
                    // [FIX-261102-13] The result is due now: reported whatever
                    // the child is doing.
                    if await !Self.awaitChildSettled(child) {
                        logger.warning("[delegate_task] child \(childId.prefix(8)) still stopping after the cut — reporting what it left")
                    }
                    break watch
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            // Idempotent with the registry's loop-end observer.
            let text = await AgentJobRegistry.lastAssistantText(sessionId: childId)
            let state: AgentJobState = cancelledForTimeout ? .timeout : (child.userDidCancel ? .cancelled : .done)
            registry.finish(job.id, state: state, result: text)
        }

        startProgressReporter(job: job, child: child, childId: childId, title: title, startedAt: startedAt)

        JobInsuranceNotification.schedule(
            jobId: job.id,
            at: startedAt.addingTimeInterval(TimeInterval(minutes * 60 + 60)),
            title: AppLocalized("Minis agent"),
            body: String(format: AppLocalized("The agent \"%@\" may have finished or been interrupted. Open to check."), title),
            userInfo: ["sessionId": job.target.parentSessionId ?? "", "childSessionId": childId, "helperJobId": job.id])

        var payload: [String: Any] = [
            "ok": true,
            "status": "running",
            "job_id": job.id,
            "child_session_id": childId,
            // [T-subagent-resume-agent-name] Which named sub agent is running.
            //
            // The two COMPLETION payloads have always carried this; this one —
            // the only payload persisted while a job is still RUNNING, which is
            // precisely the state a resume recovers from — did not. So a run
            // interrupted by a restart left the parent's stored tool_result
            // with no record of the agent, `resumeInterruptedHelper` read nil,
            // and the resume silently fell back to the built-in: a task
            // delegated to "LENS" came back as a General Sub Agent.
            "agent": job.subAgentName ?? NSNull(),
            "model_used": resolution.modelLabel,
            "model_origin": resolution.origin.rawValue,
            "budget_minutes": job.budgetClock?.totalMinutes ?? minutes,
            "converted_from_wait": converted,
            // [T-stop-scope] A turn-only Stop converts too; the model must not
            // read it as a user message it should answer.
            // [FEAT-261028-04] The notes name the message as it really
            // arrives (an <agent_callback> envelope) and the tool as it is
            // really called now (`agent_status` was folded into an action).
            "note": convertedForExpiring
                ? "This sub agent's time budget is nearly used up, so the wait was ended and the run moved to the background; it is still working. Decide now: extend it with action=\"extend\" if it deserves more time, ask the user with user_ask if you cannot judge, or do nothing and let it wrap up. Its result will arrive as a NEW MESSAGE in this conversation (<agent_callback kind=\"finished\" …>) when it is done."
                : convertedByStop
                ? "The user stopped your turn while you were waiting, but chose to keep sub agents running, so this delegation was moved to the background. Do not restart or repeat it; the agent's result will arrive as a NEW MESSAGE in this conversation (<agent_callback kind=\"finished\" …>) when it is done."
                : converted
                ? "The user sent a new message while you were waiting, so this delegation was moved to the background. Answer the user now; the agent's result will arrive as a NEW MESSAGE in this conversation (<agent_callback kind=\"finished\" …>) when it is done. Use subagent_task action=\"status\" if you need its current state."
                : "The agent is running in the background. Its result will arrive as a NEW MESSAGE in this conversation (<agent_callback kind=\"finished\" …>) when it is done — end this turn when you have nothing else to do. Use subagent_task action=\"status\" to check on it or action=\"cancel\" to stop it; do not poll in a loop.",
        ]
        // [FEAT-261028-04] Converted because time is nearly up: the warning
        // itself rides in this result, since this is the first thing the
        // parent reads.
        if convertedForExpiring, let clock = job.budgetClock {
            let now = Date()
            payload["converted_reason"] = "expiring"
            payload["time_left_s"] = Int(clock.timeLeft(now: now).rounded())
            payload["extensions"] = clock.extensions
            payload["extendable_minutes"] = clock.extendableMinutes
            payload["elapsed_s"] = Int(now.timeIntervalSince(startedAt))
            payload["summary"] = Self.runSummaryLine(child: child)
            let last = Self.runningAgentText(child)
            payload["last_message"] = last.isEmpty
                ? "(no message from the agent yet)" : String(last.prefix(Self.progressLastMessageMaxChars))
            payload["options"] = Self.expiringOptions(jobId: job.id, extendableMinutes: clock.extendableMinutes)
            logger.info("[delegate_task] EXPIRING (wait→background) job=\(job.id.prefix(8)) left=\(Int(clock.timeLeft(now: now)))s")
        }
        // This JSON is what the parent persists as the tool_result, so a
        // block reloaded after a restart still knows tier + resolved model
        // (and whatever effective model was confirmed before the parent
        // turn ended — a wait→background conversion happens mid-run).
        syncHelperModel(job: job, child: child, toolUseId: toolUseId)
        if let identity = job.modelIdentity {
            payload.merge(identity.payload()) { _, new in new }
        }
        let json = Self.jsonString(payload)
        writeParentBlock(msgIdx: msgIdx, blockIdx: blockIdx,
                         content: Self.progressLine(title: title, tool: "", status: AppLocalized("running in background"), elapsed: 0))
        logger.info("[delegate_task] BACKGROUND START job=\(job.id.prefix(8)) child=\(childId.prefix(8)) budget=\(minutes)m")
        return (json, true)
    }

    // MARK: - Time warning (FEAT-261028-04)

    /// Tell the parent that a background run is about to run out of time,
    /// and the child to put its findings on record. The run carries on.
    ///
    /// Same delivery as a progress report: a job prompt (it never interrupts
    /// the parent's own tool chain), and a warning still queued when a newer
    /// one is due is replaced. A busy parent hears about it on its next
    /// request through `QueuedCallbackReminder`, so it does not have to finish
    /// its turn before it can extend.
    func deliverExpiringWarning(job: AgentJob, child: AIChatViewModel, childId: String, title: String) {
        guard let clock = job.budgetClock, let parent = job.target.parentSessionId else { return }
        let now = Date()
        let left = clock.timeLeft(now: now)
        child.helperBudgetNotice = Self.helperBudgetWarningNotice(timeLeft: left)
        let info = SessionActivityTracker.shared.sessionToolInfo[childId]
        let lastMessage = Self.runningAgentText(child)
        let body = lastMessage.isEmpty
            ? "(no message from the agent yet)"
            : String(lastMessage.prefix(Self.progressLastMessageMaxChars))
        let summary = Self.runSummaryLine(child: child)
        job.summaryLine = summary
        syncHelperModel(job: job, child: child, toolUseId: nil)
        let text = AgentCallback(kind: .expiring,
                                 jobId: job.id,
                                 childSessionId: childId,
                                 title: title,
                                 status: "running",
                                 tier: job.modelOrigin,
                                 elapsed: AgentJobRegistry.elapsedClock(now.timeIntervalSince(clock.startedAt)),
                                 tool: info?.toolName,
                                 activity: (info?.toolStatus).map { String($0.prefix(80)) },
                                 turn: info?.loopIteration,
                                 summary: summary.hasPrefix("Summary: ") ? String(summary.dropFirst(9)) : summary,
                                 body: body,
                                 siblings: AgentJobRegistry.siblingSummary(parentSessionId: parent, excluding: job.id),
                                 modelIdentity: job.modelIdentity,
                                 agent: job.subAgentName,
                                 timeLeft: SubAgentBudgetClock.clock(left),
                                 maxMinutes: clock.totalMinutes,
                                 extensions: clock.extensions,
                                 options: Self.expiringOptions(jobId: job.id, extendableMinutes: clock.extendableMinutes)).xml
        Task { @MainActor in
            guard await ChatStore.shared.sessionExists(id: parent) else { return }
            let (vm, fresh) = ViewModelCache.shared.getOrCreate(for: parent)
            if fresh { await vm.loadSession() }
            // A stopped parent must not be woken by a warning either.
            guard !vm.delegationResultsAreMuted, job.state == .running else {
                logger.info("[delegate_task] expiring \(job.id.prefix(8)) dropped — parent stopped or job ended")
                return
            }
            if let pending = job.pendingExpiringPromptId, vm.promptQueue.contains(where: { $0.id == pending }) {
                vm.removeQueuedPrompt(id: pending)
            }
            job.pendingExpiringPromptId = nil
            let outcome = vm.submitProgrammaticPrompt(text, origin: .job(jobId: job.id), silent: true)
            if outcome == .queued { job.pendingExpiringPromptId = vm.promptQueue.last?.id }
            logger.info("[delegate_task] EXPIRING job=\(job.id.prefix(8)) left=\(Int(left))s budget=\(clock.totalMinutes)m ext=\(clock.extensions) outcome=\(String(describing: outcome))")
        }
    }

    /// `subagent_task action=extend`: add minutes to a running sub agent's
    /// budget. Works until the run is cut off, including inside the wrap-up
    /// grace, where it takes the wrap-up back and returns the tools.
    func extendAgent(job: AgentJob, args: [String: Any]) -> (output: String, success: Bool) {
        func rejected(_ reason: String, _ detail: String, extra: [String: Any] = [:]) -> (String, Bool) {
            var d: [String: Any] = ["ok": false, "status": "rejected", "job_id": job.id, "reason": reason, "detail": detail]
            d.merge(extra) { _, new in new }
            logger.info("[subagent_task] extend REJECTED job=\(job.id.prefix(8)) reason=\(reason)")
            return (Self.jsonString(d), false)
        }
        let minutes = (args["minutes"] as? Int) ?? (args["minutes"] as? Double).map(Int.init)
            ?? (args["minutes"] as? String).flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard let minutes else {
            return rejected("minutes_required", "Give `minutes`: how many minutes to add (1-\(SubAgentBudgetClock.maxExtendMinutes)).")
        }
        // [FIX-261102-13] Past the cut-off nothing is left to extend, and
        // "already finished" would hide that the same run can still go on.
        if let cid = job.runSessionId,
           job.budgetClock?.isCut == true || job.state == .timeout
            || (job.state != .running && job.budgetClock?.isWrappingUp == true) {
            return rejected("cut_off", "Too late to extend: its time budget ran out and the run was cut off; what it had is in its result. To go on with the same sub agent, call subagent_task with action=\"resume\" and child_session_id=\"\(cid)\".",
                            extra: ["state": job.state.rawValue, "child_session_id": cid])
        }
        guard job.state == .running, let cid = job.runSessionId,
              let child = ViewModelCache.shared.get(for: cid), child.isProcessing,
              var clock = job.budgetClock else {
            return rejected("already_finished", "That sub agent is no longer running; its result stands (or is on its way as a finished callback).",
                            extra: ["state": job.state.rawValue])
        }
        let now = Date()
        let wasWrappingUp = clock.isWrappingUp || child.helperWrapUpRequested
        switch clock.extend(minutes: minutes, now: now) {
        case .failure(let error):
            let detail: String = switch error {
            case .invalidMinutes: "`minutes` must be 1-\(SubAgentBudgetClock.maxExtendMinutes)."
            case .budgetCap: "The total budget is capped at \(SubAgentBudgetClock.maxTotalMinutes) min; at most \(clock.extendableMinutes) more can be added."
            case .extensionCap: "A run can be extended at most \(SubAgentBudgetClock.maxExtensions) times."
            case .cutOff: "Too late to extend: its time budget ran out and the run was cut off. Use action=\"resume\"."
            }
            return rejected(error.rawValue, detail, extra: ["max_minutes": clock.totalMinutes,
                                                            "extendable_minutes": clock.extendableMinutes])
        case .success:
            break
        }
        job.budgetClock = clock
        // The warning that prompted this, if still queued, is answered.
        if let pending = job.pendingExpiringPromptId, promptQueue.contains(where: { $0.id == pending }) {
            removeQueuedPrompt(id: pending)
        }
        job.pendingExpiringPromptId = nil
        if wasWrappingUp {
            child.helperToolStopForBudget = false   // [FIX-261102-13]
            child.helperWrapUpRevoked = true
            child.pendingSteerMessages.append(Self.helperBudgetRevivedNotice(added: minutes, total: clock.totalMinutes))
        } else {
            child.helperBudgetNotice = Self.helperBudgetExtendedNotice(added: minutes, total: clock.totalMinutes)
        }
        JobInsuranceNotification.schedule(
            jobId: job.id,
            at: clock.deadline.addingTimeInterval(Self.helperWrapUpGraceSeconds + 60),
            title: AppLocalized("Minis agent"),
            body: String(format: AppLocalized("The agent \"%@\" may have finished or been interrupted. Open to check."), job.title),
            userInfo: ["sessionId": job.target.parentSessionId ?? "", "childSessionId": cid, "helperJobId": job.id])
        logger.info("[subagent_task] EXTEND job=\(job.id.prefix(8)) +\(minutes)m total=\(clock.totalMinutes)m ext=\(clock.extensions) revived=\(wasWrappingUp)")
        return (Self.jsonString([
            "ok": true, "status": "extended", "job_id": job.id,
            "agent": job.subAgentName ?? NSNull(),
            "added_minutes": minutes,
            "max_minutes": clock.totalMinutes,
            "extensions": clock.extensions,
            "extendable_minutes": clock.extendableMinutes,
            "time_left_s": Int(clock.timeLeft(now: now).rounded()),
            "revived_from_wrap_up": wasWrappingUp,
            "detail": wasWrappingUp
                ? "Extended. It had already been asked to wrap up; that is taken back and its tools are restored. Its result still arrives as a finished callback."
                : "Extended. It keeps working; its result arrives as a finished callback. You get another time warning shortly before the new deadline.",
        ]), true)
    }

    // MARK: - Run summary (tools · turns · tokens)

    /// One line the parent model can read at a glance, built from the child
    /// vm's in-memory transcript (tool blocks) and its token counters.
    static func runSummaryLine(child: AIChatViewModel) -> String {
        var counts: [String: Int] = [:]
        var order: [String] = []
        for msg in child.messages where msg.role == .assistant {
            for block in msg.blocks where block.toolStatus != nil {
                let name = toolWireName(block.kind)
                if counts[name] == nil { order.append(name) }
                counts[name, default: 0] += 1
            }
        }
        let tools = order.isEmpty ? "none yet" : order.map { "\($0)×\(counts[$0] ?? 0)" }.joined(separator: ", ")
        let stats = child.sessionTokenStats
        func k(_ n: Int) -> String { n >= 1000 ? String(format: "%.1fk", Double(n) / 1000) : "\(n)" }
        var tokens = "in \(k(stats.input)) / out \(k(stats.output))"
        if stats.cacheRead > 0 { tokens += " (cache read \(k(stats.cacheRead)))" }
        return "Summary: tools \(tools) · turns \(stats.loopCount) · tokens \(tokens)"
    }

    // MARK: - Progress reports (T-p2-progress-report)

    static let progressIntervalFrequent: TimeInterval = 15
    static let progressIntervalModerate: TimeInterval = 60
    static let progressLastMessageMaxChars = 800

    /// [FIX-261107-21] What a RUNNING sub agent last wrote in its own words,
    /// or "" when it has written nothing yet.
    ///
    /// `SendPromptIntent.extractResponseText` answers "Task completed." when
    /// the newest assistant message holds only tool calls - the normal state of
    /// a child mid-run. The progress and time-warning callbacks passed that on
    /// as `last_message`, so a parent read "Task completed." about a child that
    /// was still working (a test iPhone Duo, 2026-11-07: the parent then cancelled
    /// it instead of extending). This takes the newest assistant text there is,
    /// skipping messages with none and text that draws nothing ("[]()").
    static func runningAgentText(_ child: AIChatViewModel) -> String {
        for msg in child.messages.reversed() where msg.role == .assistant && !msg.isInternalBridge {
            let text = msg.blocks.filter { $0.kind == .text }.map(\.content)
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            // Text that draws nothing ("[]()") is no message either.
            if !text.replacingOccurrences(of: "[]()", with: "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        }
        return ""
    }

    /// Periodically inject a `[Background task progress · …]` user message
    /// into the parent so the parent model can react mid-run. "frequent"
    /// reports every 15s only when something changed (tool, status, last
    /// message, turn); "moderate" reports every 60s regardless. A report that
    /// is still queued when the next one is due is replaced, so a busy parent
    /// never accumulates a backlog. Reports never interrupt the parent's own
    /// tool chain (they ride the gentle, defer-until-idle path).
    private func startProgressReporter(job: AgentJob, child: AIChatViewModel, childId: String,
                                       title: String, startedAt: Date) {
        let interval: TimeInterval
        switch job.progressLevel {
        case "frequent": interval = Self.progressIntervalFrequent
        case "moderate": interval = Self.progressIntervalModerate
        default: return
        }
        let onlyOnChange = job.progressLevel == "frequent"
        job.progressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self, child.isProcessing,
                      job.state == .running else { return }
                let info = SessionActivityTracker.shared.sessionToolInfo[childId]
                let lastMessage = Self.runningAgentText(child)
                let signature = "\(info?.toolName ?? "")|\(info?.toolStatus ?? "")|\(info?.loopIteration ?? 0)|\(lastMessage.prefix(200))"
                if onlyOnChange, signature == job.lastProgressSignature {
                    logger.info("[delegate_task] progress \(job.id.prefix(8)) unchanged — skipped")
                    continue
                }
                job.lastProgressSignature = signature
                let elapsed = Int(Date().timeIntervalSince(startedAt))
                let clock = elapsed >= 60 ? "\(elapsed / 60)m\(String(format: "%02d", elapsed % 60))s" : "\(elapsed)s"
                let body = lastMessage.isEmpty
                    ? "(no message from the agent yet)"
                    : String(lastMessage.prefix(Self.progressLastMessageMaxChars))
                let summary = Self.runSummaryLine(child: child)
                job.summaryLine = summary
                self.syncHelperModel(job: job, child: child, toolUseId: nil)
                // [T-p3-agent-callback-cell] Same XML envelope as the completion
                // callback; the parent UI renders it as a progress cell.
                let text = AgentCallback(kind: .progress,
                                         jobId: job.id,
                                         childSessionId: childId,
                                         title: title,
                                         status: "running",
                                         tier: job.modelOrigin,
                                         elapsed: clock,
                                         tool: info?.toolName,
                                         activity: (info?.toolStatus).map { String($0.prefix(80)) },
                                         turn: info?.loopIteration,
                                         summary: summary.hasPrefix("Summary: ") ? String(summary.dropFirst(9)) : summary,
                                         body: body,
                                         siblings: job.target.parentSessionId.flatMap {
                                             AgentJobRegistry.siblingSummary(parentSessionId: $0, excluding: job.id)
                                         },
                                         modelIdentity: job.modelIdentity,
                                         agent: job.subAgentName).xml

                // Replace a report that the parent has not consumed yet.
                if let pending = job.pendingProgressPromptId,
                   self.promptQueue.contains(where: { $0.id == pending }) {
                    self.removeQueuedPrompt(id: pending)
                }
                job.pendingProgressPromptId = nil
                let outcome = self.submitProgrammaticPrompt(text, origin: .job(jobId: job.id), silent: true)
                if outcome == .queued { job.pendingProgressPromptId = self.promptQueue.last?.id }
                logger.info("[delegate_task] progress \(job.id.prefix(8)) level=\(job.progressLevel) elapsed=\(elapsed)s outcome=\(String(describing: outcome))")
            }
        }
    }

    /// [T-stop-sibling-subagent] True when this parent turn has been stopped
    /// by the user, so a sibling delegation that finishes afterwards must not
    /// be allowed to drive the conversation forward.
    ///
    /// The real case (2026-09-07 19:59:08.9, one-second window): the parent had
    /// several `subagent_task` calls open in the same turn. The user pressed
    /// Stop on ONE card; that path cancels by CHILD session id, so it correctly
    /// silenced that child — but a sibling had reported `success` 48ms earlier
    /// and its result was still on its way into `agentHistory`. The loop's
    /// existing `userDidCancel` break never fired, because the card's Stop
    /// never touched the parent. The parent sent the sibling's result to the
    /// model, which read a completed sub-task and delegated a fresh one — a new
    /// "starting" card appeared seconds after the user thought they had stopped
    /// everything.
    ///
    /// Deliberately read live rather than captured when the delegation
    /// started: the stop can land at any point during the child's run, and
    /// only the current value knows about it.
    ///
    /// Either flag mutes. `userDidCancel` covers stopping the conversation
    /// itself; `delegationResultsMuted` covers stopping an agent from its card,
    /// which must not put the parent through a full cancel (see its comment).
    ///
    /// [T-stop-scope] Except a "Stop Current Turn Only": it sets
    /// `userDidCancel` like any stop, but the sub agents it left running are
    /// exactly the ones whose results the user chose to keep. A full stop
    /// mutes explicitly (`cancel(scope: .everything)`), so it is still covered.
    var delegationResultsAreMuted: Bool {
        !Self.delegationResultMayDriveParent(parentCancelled: userDidCancel && !stopKeepsBackgroundWork,
                                             delegationsMuted: delegationResultsMuted)
    }

    /// [T-stop-sibling-subagent] Whether a sub agent result that has just
    /// arrived may drive the parent's loop on to another turn.
    ///
    /// Pure and static so the rule can be tested without a view model, a
    /// session or a running loop — the real case is a sub-second race between
    /// a Stop and a sibling's completion, which is impractical to stage live.
    ///
    /// - Parameters:
    ///   - parentCancelled: the parent's own `userDidCancel`.
    ///   - delegationsMuted: set when the user stopped a sub agent from its
    ///     card, which does not cancel the parent turn.
    /// - Returns: true when the result may be sent to the model.
    static func delegationResultMayDriveParent(parentCancelled: Bool,
                                               delegationsMuted: Bool) -> Bool {
        !parentCancelled && !delegationsMuted
    }

    /// [T-subagent-stop-from-own-page] The user's Stop from this conversation's
    /// own page (composer Stop, "Stop & New Chat", the debug RPC). A sub agent
    /// stops through the registry exactly as its card in the parent does —
    /// parent muted, sibling set cancelled silently — so no "cancelled"
    /// callback wakes the parent. Anything else is a plain `cancel()`.
    ///
    /// [T-stop-scope] `scope` only matters for a conversation that delegates;
    /// a sub agent's own page always stops that agent as before.
    func stopByUser(scope: StopScope = .everything) {
        if isHelper, let sid = sessionId,
           AgentJobRegistry.shared.stopSubAgentByUser(
               childSessionId: sid, reason: "user stopped this sub agent from its own page") > 0 {
            return
        }
        cancel(scope: scope)
    }

    /// [T-stop-sibling-subagent] Stop this turn from being driven by sub agent
    /// results, without cancelling the turn itself.
    func muteDelegationResults(reason: String) {
        guard !delegationResultsMuted else { return }
        delegationResultsMuted = true
        logger.info("[delegate_task] parent \(self.sessionId?.prefix(8) ?? "nil") muted for sub agent results — \(reason)")
    }

    /// Locate a block by tool_use id across the message list (background
    /// completion happens long after the dispatch indices went stale).
    /// [T-agent-result-persist] A background delegate_task returned
    /// `status: running` as its tool_result, and that is what got persisted
    /// (history + DB). writeParentBlock only updates the live block, so after
    /// an app restart the block reloaded from the DB still said "running" —
    /// shown as "Interrupted" — although the job had finished and the parent
    /// had already been called back. Rewrite the stored tool_result too, in
    /// the model-facing history and in the parent's DB row.
    private func persistFinalDelegateResult(toolUseId: String, content: String, status: ToolBlockStatus) {
        let success: Bool = { if case .success = status { return true }; return false }()
        let statusText: String = {
            switch status {
            case .success: return "success"
            case .cancelled: return "cancelled"
            default: return "failed"
            }
        }()
        // [T-stop-sibling-subagent] The model-facing history is the half that
        // can restart the conversation, so it is the half the stop has to
        // withhold. The DB row below is still rewritten: the user asked to stop
        // the agents, not to lose the record of what the ones already finished
        // came back with, and the block stays readable in the transcript.
        if delegationResultsAreMuted {
            logger.info("[delegate_task] parent stopped — result for \(toolUseId.prefix(12)) kept for display, withheld from agentHistory")
        } else {
            for i in agentHistory.indices {
                for j in agentHistory[i].parts.indices {
                    if case .toolResult(let id, let name, _, _, let img, let mime, let url, let path, _) = agentHistory[i].parts[j],
                       id == toolUseId {
                        agentHistory[i].parts[j] = .toolResult(id: id, name: name, content: content, isError: !success,
                                                               imageData: img, imageMimeType: mime, pageURL: url, imageLinuxPath: path)
                    }
                }
            }
        }
        guard let sid = sessionId else { return }
        Task { @MainActor in
            let raws = await ChatStore.shared.loadMessages(sessionId: sid)
            for raw in raws where raw.role == .user {
                guard raw.parts.contains(where: { if case .toolResult(let tr) = $0 { return tr.toolUseId == toolUseId }; return false }) else { continue }
                let parts: [ContentPart] = raw.parts.map { part in
                    guard case .toolResult(let tr) = part, tr.toolUseId == toolUseId else { return part }
                    return .toolResult(ToolResult(toolUseId: tr.toolUseId, output: content, success: success,
                                                  mediaRef: tr.mediaRef, snapshot: tr.snapshot,
                                                  pageURL: tr.pageURL, status: statusText))
                }
                await ChatStore.shared.updateMessageParts(messageId: raw.id, parts: parts)
                await ChatStore.shared.markDirty(recordType: "Message", recordId: raw.id)
                logger.info("[delegate_task] persisted final result into message \(raw.id.prefix(8)) tool=\(toolUseId.prefix(12))")
                return
            }
            logger.warning("[delegate_task] final result NOT persisted — no stored tool_result for \(toolUseId.prefix(12))")
        }
    }

    /// [T-agent-model-identity] Fold the child's latest served turn into the
    /// job's identity and mirror it onto the parent block (located by
    /// tool_use id — indices go stale across the parent's later turns).
    /// Publishes only on change so the block does not re-render every tick.
    func syncHelperModel(job: AgentJob, child: AIChatViewModel, toolUseId: String?) {
        guard var identity = job.modelIdentity else { return }
        identity.merge(child.lastEffectiveModel)
        if identity != job.modelIdentity { job.modelIdentity = identity }
        guard let toolUseId else { return }
        for msg in messages where msg.role == .assistant {
            if let block = msg.blocks.first(where: { $0.toolUseId == toolUseId }) {
                if block.helperModel != identity { block.helperModel = identity }
                return
            }
        }
    }

    /// [T-subagent-link-survives-reload] Put the child link back on the parent
    /// block while the child runs.
    ///
    /// `helperChildSessionId` / `helperAgentName` live only on the in-memory
    /// block. Any reload of the parent (iCloud catch-up, reopening the chat)
    /// rebuilds its blocks from the DB without them, and the progress mirror
    /// then overwrites the block's content with a progress line — so the
    /// stored JSON's `child_session_id` cannot be parsed back either. The card
    /// lost its Stop button and the detail sheet's transcript button did
    /// nothing (field log 2026-09-26 03:13: after a sync reload at 03:13:02,
    /// three taps logged `child=nil`). Re-attached on every tick, so a reload
    /// heals within a second. Writes only on change.
    func reattachHelperBlock(toolUseId: String, childId: String, agentName: String?) {
        for msg in messages where msg.role == .assistant {
            if let block = msg.blocks.first(where: { $0.toolUseId == toolUseId }) {
                if block.helperChildSessionId != childId {
                    block.helperChildSessionId = childId
                    logger.info("[delegate_task] re-attached child \(childId.prefix(8)) to block \(toolUseId.prefix(12)) after a parent reload")
                }
                if let agentName, block.helperAgentName != agentName { block.helperAgentName = agentName }
                return
            }
        }
    }

    private func writeParentBlock(toolUseId: String, content: String, status: ToolBlockStatus? = nil) {
        for msg in messages where msg.role == .assistant {
            if let block = msg.blocks.first(where: { $0.toolUseId == toolUseId }) {
                block.content = content
                if let status, block.toolStatus != status { block.toolStatus = status }
                return
            }
        }
    }

    // MARK: - Helpers

    private func writeParentBlock(msgIdx: Int, blockIdx: Int, content: String) {
        guard msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count else { return }
        messages[msgIdx].blocks[blockIdx].content = content
    }

    static func progressLine(title: String, tool: String, status: String, elapsed: TimeInterval) -> String {
        let s = Int(elapsed)
        let clock = String(format: "%d:%02d", s / 60, s % 60)
        var parts = ["◐ \(AppLocalized("Agent")) · \(title)"]
        if !tool.isEmpty { parts.append(tool) }
        if !status.isEmpty { parts.append(String(status.prefix(80))) }
        parts.append(clock)
        return parts.joined(separator: " · ")
    }

    static func jsonString(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }

    /// [T-subagent-resume-agent-name] Recover the sub agent's name from the
    /// PERSISTED tool_result for this delegation.
    ///
    /// Why the in-memory block cannot answer this: while a delegation runs, a
    /// mirror task rewrites the parent block's `content` once a second with a
    /// progress line ("◐ Agent · title · … m:ss"). `parseDelegateResult`
    /// requires a leading `{`, so it returns nil for exactly the blocks a
    /// resume cares about. `AssistantBlock.helperAgentName` is no help either —
    /// it is `@Published` UI state that nothing writes to the database, so a
    /// restart loses it.
    ///
    /// The tool_result row, by contrast, holds the JSON the delegation returned
    /// when it started, which carries `"agent"`. That row is only rewritten by
    /// `persistFinalDelegateResult` when the job ENDS, so for an interrupted
    /// run it still holds the start payload.
    ///
    /// Returns nil only when NO row for this tool id carries a name — e.g. a
    /// delegation started by a build older than [T-subagent-resume-agent-name],
    /// whose start payload has no `"agent"` at all. That lands on the same
    /// built-in fallback as before, which is no worse than the old behaviour.
    /// Rows that merely happen to lack a name (control-call results, progress
    /// lines) are skipped, not treated as an answer — see the scan below.
    static func persistedAgentName(toolUseId: String, sessionId: String) async -> String? {
        let raws = await ChatStore.shared.loadMessages(sessionId: sessionId)
        for raw in raws where raw.role == .user {
            for part in raw.parts {
                guard case .toolResult(let tr) = part, tr.toolUseId == toolUseId else { continue }
                // [T-subagent-resume-agent-name-scan] Keep LOOKING rather than
                // giving up on the first row that does not carry a usable name.
                //
                // This used to `return nil` the moment a matching row failed any
                // of the three tests, which threw away the answer whenever
                // anything else had written under this toolUseId first. Several
                // payloads legitimately do: `agent_status` and steer results are
                // written with `"agent": job.subAgentName ?? NSNull()`, and
                // NSNull serialises to JSON `null`, so `obj["agent"] as? String`
                // is nil for them. A progress line fails `parseDelegateResult`
                // the same way. Either one appearing before the start payload
                // sent the resume to the built-in — the reported "delegated to a
                // named agent, came back as General Sub Agent".
                //
                // Skipping instead means the scan finds the start payload
                // wherever it sits among the rows for this id.
                guard let obj = parseDelegateResult(tr.output),
                      let name = obj["agent"] as? String,
                      !name.isEmpty else { continue }
                return name
            }
        }
        return nil
    }

    /// Parsed `delegate_task` result for the parent block's completed
    /// rendering and the history entry point (block content is the JSON).
    nonisolated static func parseDelegateResult(_ content: String) -> [String: Any]? {
        guard content.hasPrefix("{"), let data = content.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    /// System-prompt preamble for a helper vm — replaces the SOUL identity
    /// section. Mirrors the `minis-model-use` wording that fixed OpenMinis#103
    /// (identity pollution): describe the environment, do not assign identity.
    var helperIdentitySection: String {
        guard let cfg = helperConfig else { return "" }
        return """
        \(PlatformPrompt.helperEnvironment())
        A parent agent delegated ONE focused task to you: "\(cfg.title)". You cannot see the parent conversation and it cannot see yours; everything you need is in the task text. Work the task to completion using your tools, then finish with a single clear final answer — that final message is returned verbatim to the parent agent as the result, and it is the ONLY thing the parent receives. So the final message must contain the complete deliverable itself: the full report, document, list, code or answer the task asked for, in full — never a summary of what you did, a pointer to a file you wrote, or "see above". If you produced a file, paste its full content into the final message as well. Do not ask the parent or the user questions; make reasonable assumptions and state them. Do not restate the task or add meta-commentary.
        Browser: the browser is shared with the parent and with other agents. You may only use your own tabs (up to \(BrowserTabPool.agentTabQuota)); list_tabs shows just yours. To open a page, navigate (a tab of yours is picked or created) or use new_tab; never guess tab ids you did not receive, and reuse your tabs by navigating them instead of opening more.
        You have at most \(cfg.maxTurns) tool rounds; on the last one tools are withdrawn and you are asked to write the deliverable from what you have, so start writing before you run out. Your wall-clock budget is \(cfg.budgetMinutes) minutes, and the delegating agent may extend it; shortly before it runs out you get a time notice — when you do, write down your findings so far before carrying on. If the task genuinely exceeds what you can do at your capability level, end your final message with a line `[ESCALATE] <one-line reason>` so the parent can rerun it on a stronger model.
        \(Self.subAgentInstructionsSection(cfg.subAgentInstructions))
        """
    }

    /// [T-sub-agents-v1] The user's standing instructions for the sub agent
    /// running this task. Built-in and custom definitions take the SAME path —
    /// the built-in's instructions are the "every unnamed delegation" default
    /// and are deliberately NOT stacked onto a custom agent, which would make a
    /// custom agent's behaviour depend on text on another settings page.
    static func subAgentInstructionsSection(_ instructions: String) -> String {
        let trimmed = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return """

        --- Sub agent instructions (set by the user) ---
        \(trimmed)
        """
    }
}

extension AIChatViewModel {
    /// [T-sub-agents-queue] Start a delegation that had been waiting for a slot.
    ///
    /// The original tool call returned `status: queued` long ago, so there is no
    /// tool_result to produce here — the run reports through the job's normal
    /// completion callback. Locating the parent block by `toolUseId` (rather
    /// than the msg/block indices the original call had) is what makes this
    /// safe: those indices go stale while the delegation sits in the queue.
    @discardableResult
    func executeDelegateTaskQueued(args: [String: Any], toolUseId: String) async -> Bool {
        // [T-sub-agents-resume] A queued RESUME is not a fresh delegation: it
        // has no `task`, and its child session already exists. Route it back to
        // the resume path instead of trying to spawn a new sub agent.
        if let childId = args["__resume_child"] as? String {
            let failure = await resumeInterruptedHelper(childSessionId: childId, ask: ResumeAsk(args: args))
            if let failure {
                logger.warning("[subagent_task] queued resume failed — \(failure)")
            }
            return failure == nil
        }
        guard let (msgIdx, blockIdx) = blockIndices(forToolUseId: toolUseId) else {
            logger.warning("[subagent_task] queued start abandoned — block \(toolUseId.prefix(12)) is gone")
            return false
        }
        // Mark this as a re-entry from the queue. Without it the per-turn
        // allowance check below re-queues the delegation forever: it is
        // positional (the Nth delegate block of the turn), and the block's
        // position never changes, so a task queued for being 4th of 5 is
        // still 4th of 5 every time a slot frees.
        var args = args
        args[Self.queuedReentryKey] = true
        let r = await executeDelegateTask(args: args, toolUseId: toolUseId,
                                          msgIdx: msgIdx, blockIdx: blockIdx)
        return r.success
    }

    /// Current position of a tool block, looked up by its stable id.
    func blockIndices(forToolUseId toolUseId: String) -> (Int, Int)? {
        for (m, msg) in messages.enumerated() where msg.role == .assistant {
            if let b = msg.blocks.firstIndex(where: { $0.toolUseId == toolUseId }) {
                return (m, b)
            }
        }
        return nil
    }
}

// MARK: - Resuming an interrupted run  [T-sub-agents-resume]

extension AIChatViewModel {

    /// Prefix injected before a resumed child's next turn.
    ///
    /// A resumed sub agent reads a transcript of work it "remembers" doing, but
    /// the RUNTIME behind those tool calls is gone: the app was killed, so the
    /// browser tabs it opened are closed and the shell processes it started are
    /// dead. Files in the shared workspace survive. Without this it happily
    /// calls browser_use on a tab that no longer exists and burns rounds
    /// rediscovering that.
    static let helperResumeNotice = """
    [This run was interrupted and has been resumed. The tool results above are still valid, but all live state is gone: browser tabs are closed, shell processes have ended, and anything unsaved is lost. Files in the workspace are still there. Continue from what the transcript already establishes — reopen pages or re-run commands when you need them, and do not assume anything is still open.]
    """

    /// [T-sub-agents-resume] Restart an interrupted sub agent from its own
    /// transcript, reporting back into the SAME parent block.
    ///
    /// Nothing is read from a persisted registry, because there isn't one — the
    /// registry is in-memory by design. Every field is rebuilt from what is
    /// already on disk: the child session row carries the parent's id and the
    /// tool_use id, and the parent block's result JSON carries the title and
    /// the sub agent's name.
    ///
    /// - Returns: nil on success, or a short reason the caller can surface.
    /// [T-sub-agents-resume] `subagent_task action=resume` — the model's own
    /// way to restart what the app lost, after a sibling callback told it some
    /// runs are interrupted.
    ///
    /// Resumes one child when `child_session_id` is given, otherwise every
    /// interrupted run in this conversation.
    func executeResumeAgents(args: [String: Any]) async -> (output: String, success: Bool) {
        guard let sid = sessionId else {
            return (Self.jsonString(["ok": false, "error": "no_session"]), false)
        }
        var targets: [String] = []
        let jobArg = (args["job_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let one = (args["child_session_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !one.isEmpty {
            targets = [one]
        } else if !jobArg.isEmpty {
            // [FIX-261102-13] The description always offered job_id; it was
            // ignored, and everything interrupted was resumed instead.
            guard let child = childOfJob(parentSessionId: sid, jobId: jobArg) else {
                return (Self.jsonString(["ok": false, "error": "job_not_found", "job_id": jobArg]), false)
            }
            targets = [child]
        } else {
            targets = Self.interruptedChildIds(in: self)
        }
        guard !targets.isEmpty else {
            return (Self.jsonString([
                "ok": true, "resumed": 0,
                "detail": "No interrupted sub agents in this conversation.",
            ]), true)
        }
        let ask = ResumeAsk(args: args)
        // [FIX-261102-13] One run sent on: says which job it is now.
        let continuing = targets.count == 1 ? targets[0] : nil
        var ok: [String] = []
        var failed: [[String: Any]] = []
        for childId in targets {
            if let why = await resumeInterruptedHelper(childSessionId: childId, ask: ask) {
                failed.append(["child_session_id": childId, "reason": why])
            } else {
                ok.append(childId)
            }
        }
        logger.info("[subagent_task] RESUME action requested=\(targets.count) started=\(ok.count) failed=\(failed.count)")
        if let continuing, !ok.isEmpty,
           let job = AgentJobRegistry.shared.list().first(where: { $0.runSessionId == continuing && $0.state == .running && $0.isContinuation }),
           let clock = job.budgetClock {
            return (Self.jsonString([
                "ok": true,
                "status": "continued",
                "job_id": job.id,
                "child_session_id": continuing,
                "child_session_ids": [continuing],   // how a reloaded card knows a resume
                "budget_minutes": clock.totalMinutes,
                "total_minutes_left": max(0, SubAgentBudgetClock.maxTotalMinutes - clock.lifetimeMinutes),
                "detail": "The same sub agent goes on with all its context. Its result arrives as a finished callback, under this new job_id.",
            ]), true)
        }
        return (Self.jsonString([
            "ok": !ok.isEmpty,
            "resumed": ok.count,
            "child_session_ids": ok,
            "failed": failed.isEmpty ? NSNull() : failed,
            "detail": ok.isEmpty
                ? "None could be resumed."
                : "\(ok.count) sub agent(s) restarted; each reports back as a new message when it finishes. Do not re-delegate them.",
        ]), !ok.isEmpty)
    }

    /// [FIX-261102-13] The child a job id (or its prefix) of this conversation
    /// ran in. The registry is in memory; after a restart the record still knows.
    private func childOfJob(parentSessionId: String, jobId: String) -> String? {
        let jobs = AgentJobRegistry.shared.list().filter {
            $0.target.parentSessionId == parentSessionId && $0.id.hasPrefix(jobId)
        }
        let job = jobs.first { $0.id == jobId } ?? jobs.first
        return job?.runSessionId ?? SubAgentTerminationStore.shared.childOfJob(parentSessionId: parentSessionId, jobId: jobId)
    }

    /// [FIX-261102-13] The finished callback of a run that is being sent on,
    /// still waiting in this conversation's queue: moot, it would read as the end.
    private func dropQueuedResult(jobId: String) {
        for prompt in promptQueue where AgentCallback.parse(prompt.text)?.jobId == jobId {
            removeQueuedPrompt(id: prompt.id)
        }
    }

    /// Child session ids of this conversation's interrupted sub agents: their
    /// block still holds a "running" payload but no job backs it. A run sent on
    /// after its time keeps its block's final payload (it is what the parent
    /// read), so there its open record says the same.
    /// [T-sub-agents-queue-orphan] Flag delegations left waiting by a restart.
    ///
    /// A block persisted as `status: queued` is backed only by the registry's
    /// in-memory queue. Unlike an interrupted run it has no child session and
    /// no persisted arguments, so once the process is gone there is nothing to
    /// start it and nothing to rebuild it from: left alone it shows "Queued"
    /// for good, with no button and no path out. Flagging it lets the card say
    /// so, and lets the parent model read it as work that never happened.
    func markLostQueuedDelegations() {
        let registry = AgentJobRegistry.shared
        var lost = 0
        for msg in messages where msg.role == .assistant {
            for block in msg.blocks {
                // [T-subagent-control-not-lost] Skip control calls. `queued`
                // means two unrelated things on two unrelated queues:
                //
                //   delegate — waiting for a CONCURRENCY SLOT in the registry's
                //     in-memory `queuedDelegations`. That queue dies with the
                //     process and holds the only copy of the arguments, so a
                //     restart really does mean "never started": the check below
                //     is right for it.
                //   steer    — waiting for the CHILD to read it on its next
                //     turn (`child.pendingSteerMessages`). Nothing ever puts it
                //     in `queuedDelegations`, so `isQueued` was false from the
                //     first scan onward — not after a restart, immediately —
                //     and every steer was flagged the moment this ran.
                //
                // That is the reported contradiction: a yellow "Never started"
                // badge over a result that reads "Queued. The sub agent reads
                // it at its next turn." The badge was answering a question
                // about the wrong queue.
                //
                // Control calls are not recoverable work and have nothing to
                // report as lost: the steer either lands on the child's next
                // turn or is surfaced through `missed_steer` on the run itself.
                guard case .delegateTool = block.kind, !block.helperQueueLost,
                      !HelperBlockInfo.isControlOnly(block),
                      let obj = AIChatViewModel.parseDelegateResult(block.content),
                      (obj["status"] as? String) == "queued",
                      let tid = block.toolUseId,
                      !registry.isQueued(toolUseId: tid) else { continue }
                block.helperQueueLost = true
                lost += 1
            }
        }
        if lost > 0 {
            logger.warning("[subagent_task] \(lost) queued delegation(s) lost with the previous process — flagged as never started")
        }
    }

    /// [FEAT-261028-04] The interrupted runs of `vm` with what their parent
    /// block knows about them: title, agent and the call's `max_minutes`.
    struct InterruptedChild {
        let childId: String
        let title: String
        let agent: String?
        let argsMinutes: Int?
    }

    static func interruptedChildren(in vm: AIChatViewModel) -> [InterruptedChild] {
        let ids = interruptedChildIds(in: vm)
        return ids.map { childId in
            var title = "", agent: String?, minutes: Int?
            outer: for msg in vm.messages {
                for b in msg.blocks {
                    guard case .delegateTool(let t) = b.kind,
                          let obj = AIChatViewModel.parseDelegateResult(b.content),
                          (obj["child_session_id"] as? String) == childId else { continue }
                    title = b.toolSummary ?? t
                    agent = b.helperAgentName ?? (obj["agent"] as? String)
                    minutes = obj["budget_minutes"] as? Int
                    if minutes == nil, let raw = b.toolInputArgs, let data = raw.data(using: .utf8),
                       let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        minutes = (args["max_minutes"] as? Int) ?? (args["max_minutes"] as? Double).map(Int.init)
                    }
                    break outer
                }
            }
            return InterruptedChild(childId: childId, title: title, agent: agent, argsMinutes: minutes)
        }
    }

    /// [FEAT-261028-04] What the parent can do about an interrupted run.
    static func interruptedOptions(childId: String, budgetMinutes: Int) -> String {
        [
            "Resume: call subagent_task with action=\"resume\" and child_session_id=\"\(childId)\". It continues from its transcript on its original budget (\(budgetMinutes) min, counted afresh). Browser tabs and shell processes it had open are gone, and a command that was running when the app closed may have run only partly - check before repeating anything with side effects.",
            "Leave it: do nothing. Its transcript and any files it wrote stay, and its card keeps a Resume button for the user.",
            "Not sure it is still needed or worth the time? Ask the user with user_ask (resume / leave it).",
            "Do not delegate the same task again while this one can be resumed.",
        ].joined(separator: "\n")
    }

    /// [FEAT-261028-04] After a restart, tell this conversation's model about
    /// each sub agent the app cut off, once: an `interrupted` callback with
    /// how far it got and what can be done. Nothing is resumed on its own - a
    /// command it was running may have half run, so resuming stays an explicit
    /// action of the model (or the user's Resume button).
    ///
    /// Runs when the conversation is loaded. A run is reported only when its
    /// termination record turns `interrupted` (the app-killed case) and has
    /// not been reported yet; a run from before the record existed is old news
    /// and is left to the sibling line. A conversation from another device, a
    /// sub agent's own session, or one the user stopped is not woken.
    func notifyInterruptedSubAgents() {
        guard !isHelper, remoteDeviceId == nil, let parentSid = sessionId, !delegationResultsAreMuted else { return }
        let children = Self.interruptedChildren(in: self)
        guard !children.isEmpty else { return }
        Task { @MainActor [weak self] in
            let store = SubAgentTerminationStore.shared
            for c in children {
                guard let self, self.sessionId == parentSid else { return }
                guard let t = store.resolved(sessionId: c.childId, isLive: false),
                      t.reason == .interrupted, t.interruptNotifiedAt == nil,
                      t.parentSessionId == nil || t.parentSessionId == parentSid else { continue }
                let raws = await ChatStore.shared.loadMessages(sessionId: c.childId)
                var toolCounts: [String: Int] = [:], order: [String] = []
                var lastTool: String?
                for raw in raws where raw.role == .assistant {
                    for part in raw.parts {
                        guard case .toolUse(let tu) = part else { continue }
                        if toolCounts[tu.name] == nil { order.append(tu.name) }
                        toolCounts[tu.name, default: 0] += 1
                        lastTool = tu.name
                    }
                }
                let turns = raws.filter { $0.role == .assistant }.count
                let tools = order.isEmpty ? "none yet" : order.map { "\($0)×\(toolCounts[$0] ?? 0)" }.joined(separator: ", ")
                let lastText = await AgentJobRegistry.lastAssistantText(sessionId: c.childId)
                let body: String = {
                    if let text = lastText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                        return String(text.prefix(Self.progressLastMessageMaxChars))
                    }
                    return lastTool.map { "(no message from the agent; its last tool call was \($0))" }
                        ?? "(no message from the agent yet)"
                }()
                let lastAt = raws.map(\.createdAt).max() ?? t.startedAt
                let budget = t.budgetMinutes ?? c.argsMinutes ?? Self.helperDefaultMinutes
                let title = c.title.isEmpty ? AppLocalized("Agent") : c.title
                let text = AgentCallback(kind: .interrupted,
                                         jobId: t.jobId,
                                         childSessionId: c.childId,
                                         title: title,
                                         status: "interrupted",
                                         tier: nil,
                                         elapsed: AgentJobRegistry.elapsedClock(max(0, lastAt.timeIntervalSince(t.startedAt))),
                                         tool: nil, activity: nil, turn: nil,
                                         summary: "tools \(tools) · turns \(turns)",
                                         body: body,
                                         siblings: AgentJobRegistry.siblingSummary(parentSessionId: parentSid, excluding: t.jobId),
                                         agent: c.agent,
                                         maxMinutes: budget,
                                         options: Self.interruptedOptions(childId: c.childId, budgetMinutes: budget)).xml
                // Marked before the send: a second load racing this one must
                // not report the same run twice.
                guard store.markInterruptNotified(sessionId: c.childId) else { continue }
                let outcome = self.submitProgrammaticPrompt(text, origin: .job(jobId: t.jobId), silent: true)
                logger.info("[subagent_task] INTERRUPTED notice child=\(c.childId.prefix(8)) job=\(t.jobId.prefix(8)) parent=\(parentSid.prefix(8)) outcome=\(String(describing: outcome))")
            }
        }
    }

    static func interruptedChildIds(in vm: AIChatViewModel) -> [String] {
        var out: [String] = []
        for msg in vm.messages {
            for b in msg.blocks {
                guard case .delegateTool = b.kind,
                      let obj = AIChatViewModel.parseDelegateResult(b.content),
                      let child = obj["child_session_id"] as? String,
                      (obj["status"] as? String) == "running"
                        || SubAgentTerminationStore.shared.record(for: child)?.reason == .running else { continue }
                let alive = AgentJobRegistry.shared.list().contains {
                    $0.runSessionId == child && ($0.state == .running || $0.state == .pending)
                }
                if !alive, !out.contains(child) { out.append(child) }
            }
        }
        return out
    }

    @discardableResult
    func resumeInterruptedHelper(childSessionId childId: String, ask: ResumeAsk = ResumeAsk()) async -> String? {
        guard !isHelper else { return "a sub agent cannot resume another" }
        guard let parentSid = sessionId else { return "no session" }
        guard await ChatStore.shared.sessionExists(id: childId) else {
            return "that sub agent's session no longer exists"
        }
        let registry = AgentJobRegistry.shared
        // Already running (double tap, or it was resumed from another surface).
        if registry.list().contains(where: { $0.runSessionId == childId
            && ($0.state == .running || $0.state == .pending) }) {
            return nil
        }
        // [FIX-261102-13] Its job was reported at the cut-off, but a tool that
        // ignored the stop can still hold its session.
        if let live = ViewModelCache.shared.get(for: childId),
           SubAgentTerminationRules.stillStopping(activeLoops: live.helperActiveLoops, isProcessing: live.isProcessing) {
            return "it is still stopping a command from its last run; try again in a moment"
        }

        // ── Rebuild the identity from persisted state ────────────────────
        guard let childSession = await ChatStore.shared.getSession(childId),
              let toolUseId = childSession.parentToolUseId,
              childSession.parentSessionId == parentSid else {
            return "that sub agent is not part of this conversation"
        }
        // Split into statements on purpose: as one chained expression this
        // defeats the type checker (it reported "failed to produce diagnostic").
        var parentBlock: AssistantBlock?
        for msg in messages {
            if let b = msg.blocks.first(where: { $0.toolUseId == toolUseId }) {
                parentBlock = b
                break
            }
        }
        var payload: [String: Any]?
        if let parentBlock {
            payload = AIChatViewModel.parseDelegateResult(parentBlock.content)
        }
        var title = AppLocalized("Agent")
        if let t = payload?["title"] as? String, !t.isEmpty {
            title = t
        } else if let t = childSession.title, !t.isEmpty {
            title = t
        }
        // The definition may have been renamed or deleted while the app was
        // away; falling back to the built-in keeps the run possible, and the
        // result records which one actually ran.
        //
        // [T-subagent-resume-agent-name] `payload` is nil whenever the parent
        // block's content is a progress line rather than JSON — which is the
        // normal state of a RUNNING delegation, and therefore the normal state
        // of anything worth resuming. The name is recovered from the persisted
        // tool_result instead; see `resumeAgentName`.
        var agentName = payload?["agent"] as? String
        if agentName?.isEmpty ?? true {
            agentName = await Self.persistedAgentName(toolUseId: toolUseId, sessionId: parentSid)
        }
        let roster = SubAgentStore.shared.subAgents
        var subAgent = roster.first { $0.isBuiltIn } ?? SubAgentDefinition.makeBuiltIn()
        var namedAgentMissing: String?
        if let agentName, !agentName.isEmpty {
            if let named = roster.first(where: { $0.name == agentName }) {
                subAgent = named
            } else {
                // [T-subagent-resume-agent-name] Only a genuinely absent
                // definition may degrade the run to the built-in, and when it
                // does the user is told which name went missing rather than
                // being handed a General Sub Agent with no explanation.
                namedAgentMissing = agentName
                logger.warning("[subagent_task] RESUME agent \"\(agentName)\" no longer exists — falling back to the built-in")
            }
        }

        guard let resolution = SubAgentModelResolver.resolve(subAgent: subAgent, parent: self) else {
            return "no model is configured to run it on"
        }
        // [FEAT-261028-04] The budget it was delegated with, not the default:
        // the termination record keeps it across a kill; a run from before
        // that field falls back to the original call's `max_minutes`.
        var budget = SubAgentTerminationStore.shared.record(for: childId)?.budgetMinutes
        if budget == nil, let raw = parentBlock?.toolInputArgs, let data = raw.data(using: .utf8),
           let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            budget = (args["max_minutes"] as? Int) ?? (args["max_minutes"] as? Double).map(Int.init)
        }
        if budget == nil { budget = payload?["budget_minutes"] as? Int }
        var minutes = max(1, min(Self.helperMaxMinutes, ask.minutes ?? budget ?? Self.helperDefaultMinutes))
        // [FIX-261102-13] Sent on after its time: told so, and on what is left
        // of the total, which a continuation cannot get round.
        let record = SubAgentTerminationStore.shared.record(for: childId)
        let ended = record?.timeBudgetEnded == true ? record : nil
        // [FEAT-261102-03] Answered inside its time. A child with no record
        // (older, or dropped past the store's capacity) says so on its card.
        let answered = ended == nil && (record?.reason == .completed
            || (record == nil && (payload?["status"] as? String) == "completed"))
        let followUp = ask.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if answered, followUp.isEmpty {
            return "it already finished and its result stands; say what it should do next in `message`"
        }
        let continuing = ended != nil || answered
        var priorMinutes = record?.spentMinutes ?? 0
        if continuing {
            let cap = SubAgentBudgetClock.maxTotalMinutes
            let open = record?.minutesLeft ?? SubAgentTerminationRules.minutesLeftWithoutRecord(
                elapsedSeconds: payload?["elapsed_s"] as? Int, budget: budget, fallback: Self.helperDefaultMinutes)
            switch SubAgentTerminationRules.resumeBudget(asked: ask.minutes, original: budget, left: open,
                                                         fallback: Self.helperDefaultMinutes) {
            case .usedUp: return "its \(cap) min total budget is used up; delegate what is left as a new task"
            case .tooMany(let left): return "only \(left) min of its \(cap) min total budget are left; ask for at most that"
            case .minutes(let m): minutes = m
            }
            priorMinutes = cap - open
        }

        // ── Slot / queue, exactly as a fresh delegation ──────────────────
        // [T-limits-per-parent] This conversation's own slots; a resume coming
        // back from the queue holds a reservation under this tool_use id.
        guard registry.canStartChildJob(parent: parentSid, excludingReservation: toolUseId) else {
            let args: [String: Any] = ["__resume_child": childId, "tool_title": title, "message": ask.message ?? NSNull(), "minutes": ask.minutes ?? NSNull()]
            // A full queue refuses, and says so - reporting "queued" here left a
            // resume that would never start.
            guard registry.enqueueDelegation(.init(parentSessionId: parentSid, args: args, toolUseId: toolUseId)) else {
                return "this conversation already has \(AgentJobRegistry.maxChildJobsPerParent) sub agents running and \(AgentJobRegistry.maxQueuedDelegationsPerParent) queued; it was NOT queued - resume it again once some finish"
            }
            // [FEAT-261102-03] A run going on leaves its block alone: what it
            // holds is the result the parent has, and read again at the start.
            if !continuing {
                writeParentBlock(toolUseId: toolUseId,
                                 content: Self.jsonString([
                                    "ok": true, "status": "queued",
                                    "detail": "All \(AgentJobRegistry.maxChildJobsPerParent) sub agent slots of this conversation are busy; this resume is queued and starts when one frees.",
                                 ]),
                                 status: .running)
            }
            return nil
        }
        // Held until the resumed job is running (see executeDelegateTask).
        registry.reserveChildStart(key: toolUseId, parent: parentSid)
        defer { registry.releaseChildStart(key: toolUseId) }

        // ── Child VM ─────────────────────────────────────────────────────
        // [T-vmcache-pools] Resume path — same child pool as the start path.
        let (child, fresh) = ViewModelCache.shared.getOrCreate(for: childId, kind: .child)
        if fresh || child.messages.isEmpty { await child.loadSession() }
        child.sessionSource = sessionSource
        child.memoryEnabled = false
        child.suppressGeneralCompletionNotification = true
        child.browserTabPool = browserTabPool

        let job = registry.register(title: title, origin: .tool, trigger: .immediate,
                                    target: .childOfCurrent(parentSessionId: parentSid,
                                                            parentToolUseId: toolUseId),
                                    prompt: nil, then: .followUpParent(template: nil))
        job.modelOrigin = resolution.origin.rawValue
        job.subAgentName = subAgent.name
        job.modelIdentity = HelperModelIdentity.make(resolution: resolution)
        // [FIX-261102-13] Going on after a timeout is no interrupted run:
        // nothing was lost, and its result must not say so.
        job.wasResumed = !continuing
        job.isContinuation = continuing
        // [FEAT-261102-03] Judged by what the block holds, not by the record:
        // a run killed while going on is `interrupted` by then, and its block
        // still holds the result from before.
        if let parentBlock, let status = parentBlock.toolStatus,
           SubAgentTerminationRules.holdsFinalResult(payloadStatus: payload?["status"] as? String) {
            job.keptParentResult = (parentBlock.content, status)
        }

        child.helperConfig = HelperConfig(parentSessionId: parentSid,
                                          parentToolUseId: toolUseId,
                                          jobId: job.id,
                                          maxTurns: Self.helperMaxTurns,
                                          title: title,
                                          modelOrigin: resolution.origin,
                                          subAgentId: subAgent.id,
                                          subAgentName: subAgent.name,
                                          subAgentInstructions: subAgent.instructions)
        child.helperConfig?.budgetMinutes = minutes
        // [FIX-261107-23] Now that it is a helper, its /var/minis is the
        // parent's sandbox: loadSession mounted the child's own folders.
        child.mountMinis(for: childId)
        // [FEAT-261028-04] A cached child vm may still carry the last run's
        // wrap-up state; the resumed run starts on a clean clock.
        child.helperWrapUpRequested = false
        child.helperWrapUpRevoked = false
        child.helperBudgetNotice = nil
        child.helperToolStopForBudget = false   // [FIX-261102-13]
        child.helperAwaitingModel = false
        child.helperClosingAttempted = false   // [FEAT-261102-03] one per run
        ProviderConfigStore.shared.setBinding(
            SessionModelBinding(sessionId: childId, primarySource: resolution.source), for: childId)
        // [T-subagent-thinking-inherit] A resumed run re-resolves its model, so
        // it re-seeds the level too — otherwise resuming an interrupted sub
        // agent would silently drop it back to `.off` for the rest of the run.
        Self.seedChildThinkingLevel(childId: childId, parentSessionId: parentSid,
                                    resolution: resolution, subAgent: subAgent)

        // [T-sub-agents-resume] Re-attach the child to its parent block, the
        // same link the fresh delegation makes at the top of this file.
        // Without it the block keeps a nil `helperChildSessionId`, and every
        // surface that reaches the child through it goes dead: the detail
        // sheet's transcript button did nothing, because its only fallback —
        // parsing the child id back out of the block's JSON result — stops
        // working the moment the resumed run overwrites `content` with a
        // progress line.
        for msg in messages where msg.role == .assistant {
            if let block = msg.blocks.first(where: { $0.toolUseId == toolUseId }) {
                block.helperChildSessionId = childId
                block.helperModel = job.modelIdentity
                if block.toolSummary?.isEmpty ?? true { block.toolSummary = title }
                break
            }
        }

        // ── Continue the run ─────────────────────────────────────────────
        // The notice goes in as a normal programmatic prompt, so the child
        // reads it at the top of its next turn like any other injected text.
        child.helperStallCount = 0   // [FIX-261107-22]
        child.helperStallHintSent = false
        child.helperStoppedForTimeout = false   // [T-subagent-timeout-reason] fresh run
        let notice: String
        if ended != nil {
            notice = Self.helperContinueNotice(message: ask.message, minutes: minutes)
        } else if answered {
            notice = Self.helperFollowUpNotice(message: followUp, minutes: minutes)
        } else if let message = ask.message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
            notice = Self.helperResumeNotice + "\n" + message
        } else {
            notice = Self.helperResumeNotice
        }
        let outcome = child.submitProgrammaticPrompt(notice, origin: .job(jobId: job.id), silent: true)
        guard outcome == .sent else {
            job.then = AgentJobThen.none
            registry.finish(job.id, state: .failed, result: nil)
            return "the sub agent session did not restart (\(String(describing: outcome)))"
        }
        registry.markRunning(job.id, sessionId: childId)
        registry.releaseChildStart(key: toolUseId)   // [T-limits-per-parent] counted as running now
        // [FIX-261102-13] A continued run keeps the original budget on record:
        // it is the default for the next continuation.
        SubAgentTerminationStore.shared.begin(sessionId: childId, jobId: job.id, parentSessionId: parentSid,
                                              budgetMinutes: continuing ? nil : minutes)
        // [T-sub-agents-badge] Same rule on resume: named once it is running.
        for msg in messages where msg.role == .assistant {
            if let block = msg.blocks.first(where: { $0.toolUseId == toolUseId }) {
                block.helperAgentName = subAgent.name
                break
            }
        }
        // [T-subagent-resume-agent-name] Say so when the named agent is gone.
        // Silently running a task delegated to "LENS" as a General Sub Agent is
        // the surprise this whole fix exists to remove; when the definition
        // really has been deleted the fallback is correct, but it must not be
        // invisible. Uses the existing transient-banner channel rather than the
        // return value, which every caller treats strictly as "resume failed".
        if let missing = namedAgentMissing {
            transientNotice = String(format: AppLocalized("Sub agent \"%@\" no longer exists — resumed with the built-in agent"), missing)
        }
        logger.info("[subagent_task] RESUME job=\(job.id.prefix(8)) child=\(childId.prefix(8)) parent=\(parentSid.prefix(8)) agent=\(subAgent.name) recovered=\(agentName ?? "nil")")

        // Budget restarts: the original clock died with the process, and the
        // user has confirmed a fresh clock is the intended behaviour.
        // [FEAT-261028-04] ...on the run's own budget, not the default 10.
        logger.info("[subagent_task] RESUME job=\(job.id.prefix(8)) budget=\(minutes)m (recorded=\(budget.map(String.init) ?? "nil"))")
        // [FIX-261102-13] What it had before counts against the total.
        var clock = SubAgentBudgetClock(minutes: minutes, startedAt: Date())
        clock.priorMinutes = priorMinutes
        job.budgetClock = clock
        let started = startBackgroundHelper(job: job, child: child, childId: childId,
                                            toolUseId: toolUseId, resolution: resolution,
                                            modelOrigin: resolution.origin,
                                            minutes: minutes, title: title,
                                            startedAt: clock.startedAt, msgIdx: 0, blockIdx: 0, converted: false)
        // [FIX-261102-13] The card follows the run. The history is left alone:
        // the result in it is what the parent read, and in wait mode the only
        // copy. `interruptedChildIds` finds a kill by the open record.
        if continuing {
            writeParentBlock(toolUseId: toolUseId, content: started.output, status: .running)
        }
        // A run the clock ended has no use for its queued callback. An answer
        // that has not reached the parent yet stays in the queue.
        if let ended {
            dropQueuedResult(jobId: ended.jobId)
        }
        return nil
    }
}

/// [FIX-261102-13] What `action=resume` asks of the run.
struct ResumeAsk {
    var message: String?
    var minutes: Int?

    init(message: String? = nil, minutes: Int? = nil) {
        self.message = message
        self.minutes = minutes
    }

    init(args: [String: Any]) {
        message = args["message"] as? String
        minutes = (args["minutes"] as? Int) ?? (args["minutes"] as? Double).map(Int.init)
            ?? (args["minutes"] as? String).flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }
}
