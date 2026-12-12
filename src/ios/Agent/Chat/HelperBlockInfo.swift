import Foundation

/// What a helper block's content currently says, in structured form.
struct HelperBlockInfo {
    enum Phase {
        case starting
        /// `tool` is the child's own tool currently executing (shell_execute,
        /// browser_use …), shown with its icon so the agent block reads like
        /// any other tool that is mid-flight. [T-agent-inner-tool-status]
        case running(tool: String?, activity: String, clock: String)
        case finished(status: String, tier: String?, model: String?, elapsedSeconds: Int?,
                      summary: String, escalation: Bool, background: Bool, childSessionId: String?)
    }
    let title: String
    let phase: Phase
    /// [T-agent-model-identity] tier / resolved / effective model. Live from
    /// the block while the agent runs (HelperRunner mirrors the child's
    /// confirmed model into it), from the persisted payload after a reload.
    let model: HelperModelIdentity?
    /// [T-sub-agents-v1] Sub agent display name, when the run used a custom one.
    /// nil for the built-in, so an ordinary delegation's block is unchanged.
    let agent: String?
    /// [T-subagent-error-surface] Short attribution for a failed run ("Rate
    /// limited"), when the error text could be classified. nil otherwise —
    /// the card then keeps the plain "Failed".
    let errorKind: String?
    /// The child's raw error text, for the detail sheet. Never shown on the
    /// card: it can be a paragraph, and the card has room for a label.
    let errorDetail: String?

    init(title: String, phase: Phase, model: HelperModelIdentity? = nil, agent: String? = nil,
         errorKind: String? = nil, errorDetail: String? = nil) {
        self.title = title; self.phase = phase; self.model = model; self.agent = agent
        self.errorKind = errorKind; self.errorDetail = errorDetail
    }

    /// [T-subagent-error-surface] What the status chip should read. A failed
    /// run names its cause when one could be attributed, because "Failed"
    /// alone tells the user nothing they can act on — a rate limit, a dead
    /// network and a context overflow need three different responses.
    var statusText: String {
        guard case .finished(let status, _, _, _, _, _, _, _) = phase else {
            return HelperBlockInfo.statusLabel("running")
        }
        if status == "failed", let kind = errorKind { return kind }
        return HelperBlockInfo.statusLabel(status)
    }

    /// The built-in's name is suppressed: showing "General Sub Agent" on every
    /// ordinary delegation would be noise, and the block already reads "Agent".
    static func customAgentName(_ raw: String?) -> String? {
        guard let n = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty else { return nil }
        return n == AppLocalized("General Sub Agent") ? nil : n
    }

    static func parse(_ block: AssistantBlock) -> HelperBlockInfo {
        let title: String = {
            if let s = block.toolSummary, !s.isEmpty { return s }
            if case .delegateTool(let t) = block.kind, !t.isEmpty { return t }
            return AppLocalized("Agent")
        }()
        let content = block.content.trimmingCharacters(in: .whitespacesAndNewlines)

        // Result JSON (wait mode result, background start/finish, rejection).
        if let obj = AIChatViewModel.parseDelegateResult(content) {
            // The live value carries every confirmation the payload has and
            // more (a running block's payload is the start snapshot).
            let model = block.helperModel ?? HelperModelIdentity(payload: obj)
            var status = (obj["status"] as? String) ?? "unknown"
            if status == "running" {
                // The persisted tool_result says "running"; the block's live
                // status says whether the job is still alive. After an app
                // restart the job is gone (registry is in-memory), so the
                // honest reading is "interrupted", not "running forever".
                if case .running = block.toolStatus {
                    // A progress callback carries the live tool/activity.
                    let activity = (obj["activity"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        ?? AppLocalized("running in background")
                    let tool = (obj["tool"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    return HelperBlockInfo(title: title, phase: .running(tool: tool, activity: activity, clock: ""),
                                           model: model, agent: block.helperAgentName)
                }
                status = "interrupted"
            }
            // [T-sub-agents-queue-orphan] Same reasoning one state earlier.
            // A delegation waiting for a slot exists ONLY in the registry's
            // in-memory queue — unlike an interrupted run it has no child
            // session and no persisted args, so after a restart there is
            // nothing left to start it and nothing to rebuild it from. Left
            // as "Queued" it would spin forever with no button and no way
            // out. Reported as its own state so the parent model reads it as
            // work that never happened and re-delegates.
            //
            // [T-subagent-control-not-lost] Never for a control call. The
            // producer no longer flags those, but a block flagged by an
            // earlier build keeps `helperQueueLost` for the life of the object,
            // so the read side has to agree or the contradictory badge would
            // survive on screen until the session is reloaded.
            if status == "queued", block.helperQueueLost, !isControlOnly(block) {
                status = "queue_lost"
            }
            let result = (obj["result"] as? String) ?? (obj["detail"] as? String) ?? ""
            let firstLine = result.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let summary = firstLine.count > 140 ? String(firstLine.prefix(140)) + "…" : firstLine
            return HelperBlockInfo(title: title, phase: .finished(
                status: status,
                tier: obj["tier_used"] as? String,
                model: obj["model_used"] as? String,
                elapsedSeconds: (obj["elapsed_s"] as? Int) ?? (obj["elapsed_s"] as? Double).map(Int.init),
                summary: summary,
                escalation: (obj["escalation_requested"] as? Bool) ?? false,
                background: obj["delivered_as"] != nil,
                childSessionId: obj["child_session_id"] as? String), model: model,
                agent: block.helperAgentName ?? (obj["agent"] as? String),
                errorKind: obj["error_kind"] as? String,
                errorDetail: obj["error_detail"] as? String)
        }

        // Progress line: "◐ Helper · <title> · [tool ·] [status ·] m:ss"
        if content.hasPrefix("◐") {
            var parts = content.components(separatedBy: " · ")
            if parts.count >= 2 { parts.removeFirst(2) }     // icon+label, title
            let clock = parts.last.flatMap { $0.contains(":") && $0.count <= 6 ? $0 : nil } ?? ""
            if !clock.isEmpty { parts.removeLast() }
            // First remaining part is the child's tool name when it looks
            // like one (progressLine puts it right after the title).
            var tool: String? = nil
            if let first = parts.first, Self.looksLikeToolName(first) {
                tool = first
                parts.removeFirst()
            }
            let activity = parts.joined(separator: " · ")
            return HelperBlockInfo(title: title, phase: .running(tool: tool, activity: activity, clock: clock),
                                   model: block.helperModel, agent: block.helperAgentName)
        }
        return HelperBlockInfo(title: title, phase: .starting, model: block.helperModel,
                               agent: block.helperAgentName)
    }

    /// The tier chip text: the tier that ran, with the requested one in
    /// front when the resolver degraded it ("sub → primary").
    static func tierLabel(_ model: HelperModelIdentity?, fallback: String?) -> String? {
        guard let used = model?.tierUsed ?? fallback else { return nil }
        if let model, model.tierDegraded, let req = model.tierRequested { return "\(req) → \(used)" }
        return used
    }

    /// [T-sub-agents-control-hidden] True for a `subagent_task` call that only
    /// INSPECTED or STEERED other runs — status, steer, cancel, resume.
    ///
    /// Those calls produce no work of their own: they are the model reading or
    /// nudging its own sub agents, and rendering each as a block puts rows in
    /// the transcript that the user cannot act on and did not ask for. The
    /// delegation itself still renders — that one represents real work.
    ///
    /// Detected from the RESULT rather than the arguments, because the block is
    /// what survives a reload and the arguments are not kept on it. Each
    /// control action returns a shape no delegation ever does.
    /// [T-subagent-control-row] One line describing a control call, for the
    /// compact row that replaces the hidden cell. nil when the block is not a
    /// control call.
    ///
    /// Reads the same two sources as `isControlOnly`: the call's own arguments
    /// when the block still has them, else the result's shape.
    static func controlSummary(_ block: AssistantBlock) -> String? {
        guard isControlOnly(block) else { return nil }
        let obj = AIChatViewModel.parseDelegateResult(block.content)
        var action: String?
        if let raw = block.toolInputArgs,
           let d = raw.data(using: .utf8),
           let args = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            action = (args["action"] as? String)?.lowercased()
        }
        // Fall back to the result's shape for a reloaded block.
        if action == nil, let obj {
            if obj["agents"] != nil { action = "status" }
            else if obj["child_session_ids"] != nil { action = "resume" }
            else if (obj["status"] as? String) == "extended" || obj["added_minutes"] != nil { action = "extend" }
            else if obj["job_id"] != nil { action = "steer" }
        }
        switch action {
        case "status":
            // The count is what makes the line worth reading — "checked on 3"
            // says something "checked on sub agents" does not.
            if let agents = obj?["agents"] as? [Any] {
                return String(format: AppLocalized("Checked %d sub agent(s)"), agents.count)
            }
            return AppLocalized("Checked sub agent status")
        case "resume":
            if let ids = obj?["child_session_ids"] as? [Any] {
                return String(format: AppLocalized("Resumed %d sub agent(s)"), ids.count)
            }
            return AppLocalized("Resumed a sub agent")
        case "steer":
            return AppLocalized("Sent a course correction")
        case "cancel":
            return AppLocalized("Stopped a sub agent")
        case "extend":
            // [FEAT-261028-04] The added minutes when it went through.
            if let added = obj?["added_minutes"] as? Int {
                return String(format: AppLocalized("Extended a sub agent by %d min"), added)
            }
            return AppLocalized("Asked to extend a sub agent")
        default:
            return AppLocalized("Sub agent control")
        }
    }

    /// [T-subagent-control-capsule] What the parent SENT with a control call —
    /// the steer text, the ids it resumed — for the detail sheet.
    ///
    /// The result JSON records what came back; only the arguments record what
    /// went out, and for a steer that text is the entire content of the
    /// interaction. Without it the sheet could say a correction was sent but
    /// never what it said.
    static func controlPayload(_ block: AssistantBlock) -> String? {
        guard isControlOnly(block), let raw = block.toolInputArgs,
              let d = raw.data(using: .utf8),
              let args = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        else { return nil }
        if let m = (args["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !m.isEmpty {
            return m
        }
        if let ids = args["child_session_ids"] as? [String], !ids.isEmpty {
            return ids.map { String($0.prefix(8)) }.joined(separator: "\n")
        }
        if let cid = args["child_session_id"] as? String, !cid.isEmpty {
            return String(cid.prefix(8))
        }
        return nil
    }

    /// [FIX-261105-01] What a control call got BACK, for the detail sheet's
    /// Result card: the result JSON, indented (keys sorted), or the text as is
    /// when it is not JSON. Nil for a delegation, and while there is no result
    /// yet (empty, or a live `◐` progress line).
    ///
    /// A status call's answer is an `agents` array with no `result` field, so
    /// the delegation path (`HelperDetailCard.resultText`) found nothing and
    /// the card read "No deliverable was returned" over a real answer. Same
    /// rule as Windows `tools::control_result` (6c3fc1dc8); Android's
    /// HelperControlDetailContent already shows the returned JSON.
    static func controlResult(_ block: AssistantBlock) -> String? {
        guard isControlOnly(block) else { return nil }
        return controlResultText(block.content)
    }

    /// The text half of `controlResult`, split out so it can be tested
    /// without an AssistantBlock.
    static func controlResultText(_ content: String) -> String? {
        let c = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty, !c.hasPrefix("◐") else { return nil }
        guard let data = c.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              obj is [String: Any] || obj is [Any],
              let pretty = try? JSONSerialization.data(
                  withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ),
              let text = String(data: pretty, encoding: .utf8)
        else { return c }
        return text
    }

    static func isControlOnly(_ block: AssistantBlock) -> Bool {
        guard case .delegateTool = block.kind else { return false }
        // The call's own `action` when the arguments are on the block: the
        // direct answer to "was this a control call". A control call's effect
        // lands on the block of the run it acted on (resume writes through the
        // child's parentToolUseId), so its own block would only be a duplicate
        // row for work shown elsewhere.
        if let raw = block.toolInputArgs,
           let d = raw.data(using: .utf8),
           let args = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let action = (args["action"] as? String)?.lowercased() {
            return action != "delegate"
        }
        // Fallback for a reloaded block whose arguments were not kept: infer
        // from the result's shape.
        guard let obj = AIChatViewModel.parseDelegateResult(block.content) else { return false }
        // A delegation ALWAYS carries child_session_id — it is the run it
        // started. Control calls never do. Testing that first is what keeps a
        // resumed delegation visible: its result also has a `resumed` key (the
        // marker saying the run was interrupted midway), and keying on that
        // hid the very block the user had just resumed. Bridged JSON booleans
        // also read as Int, so `resumed is Int` matched `resumed: true`.
        if obj["child_session_id"] is String { return false }
        if obj["agents"] != nil { return true }                  // action=status
        if obj["child_session_ids"] != nil { return true }        // action=resume
        if let s = obj["status"] as? String, s == "queued", obj["job_id"] != nil { return true }  // steer
        if let s = obj["status"] as? String, s == "extended" { return true }                    // extend
        if let r = obj["reason"] as? String,
           ["already_finished", "child_not_running", "budget_cap", "extension_cap",
            "invalid_minutes", "minutes_required"].contains(r) { return true }
        return false
    }

    static func looksLikeToolName(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 32 && s.allSatisfy { $0.isLetter && $0.isLowercase || $0 == "_" || $0.isNumber }
    }

    var isRunning: Bool {
        switch phase {
        case .starting, .running: return true
        case .finished: return false
        }
    }

    static func statusLabel(_ status: String) -> String {
        switch status {
        case "completed": return AppLocalized("Done")
        // [T-subagent-no-deliverable-status] The loop ended cleanly but wrote
        // no final answer. Deliberately NOT "Failed": nothing broke, and the
        // transcript is intact — there is simply nothing to hand back.
        case "no_deliverable": return AppLocalized("No result")
        case "cancelled": return AppLocalized("Cancelled")
        case "timeout": return AppLocalized("Timed out")
        case "failed": return AppLocalized("Failed")
        case "rejected": return AppLocalized("Rejected")
        case "interrupted": return AppLocalized("Interrupted")
        case "queued": return AppLocalized("Queued")
        case "queue_lost": return AppLocalized("Never started")
        // [T-subagent-unknown-status-label] Never surface the raw token.
        // A payload with no `status` key (a start/progress snapshot that was
        // never overwritten by the final JSON) fell through to here and put
        // the literal string "unknown" on screen in red — an internal value
        // leaking into the UI, and one that reads as an error when all it
        // means is that the app cannot tell. Anything unrecognised is reported
        // as not-known rather than as failure.
        default: return AppLocalized("Status unknown")
        }
    }

    static func elapsedLabel(_ seconds: Int) -> String {
        seconds >= 60 ? "\(seconds / 60)m \(seconds % 60)s" : "\(seconds)s"
    }
}
