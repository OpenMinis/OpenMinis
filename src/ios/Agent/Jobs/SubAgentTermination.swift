import Foundation

private let logger = AppLogger(category: "SubAgentTermination")

// [T-subagent-termination] How a sub agent run ended, recorded on the CHILD
// session so it can be read back after the fact.
//
// Before this, the reason a run ended lived in two places only: the
// in-memory AgentJobRegistry (gone after a restart) and the JSON of the
// parent's tool_result. The child session itself carried nothing, and every
// abnormal ending - an empty model reply (dropped by ChatStore's
// empty-assistant filter, its error with it), a request that failed after
// its retries, a cancel from the parent, the budget cut, the app being
// killed - left the same transcript: the last message is a tool result.
// `minis-sessions-cli status` could not tell them apart (field report
// 2026-10-04: 10 of 72 sub agent sessions "ended on a tool result").
//
// One record per child session, device-local (not synced: it describes a run
// on this device). Written `running` when the run starts and finalised when
// it ends; a record still `running` whose run is no longer alive is reported
// as `interrupted` - that is the app-killed case, which has no ending path to
// write from.

// BEGIN SubAgentTerminationCore
struct SubAgentTermination: Codable, Equatable {
    enum Reason: String, Codable {
        case running
        /// Ended with a final answer.
        case completed
        /// The time budget ran out without a final answer.
        case timeout
        /// Ended with no answer right after a failed tool call.
        case toolError = "tool_error"
        /// Stopped by the user, the parent, or the parent's Stop.
        case cancelled
        /// Still recorded as running, but the run is gone (app killed).
        case interrupted
        /// The model request failed, or the model returned no text.
        case modelError = "model_error"
        /// [FIX-261107-22] The model's stream went silent mid-request (the
        /// stall watchdog) and the retries ran out. Told apart from
        /// `modelError`: it was reported as "the model returned no text".
        case stalled
    }

    /// How the result reached the parent.
    enum Delivery: String, Codable {
        /// Wait mode: the result was the delegate_task call's own return value.
        case inline
        /// Background mode: finished, the callback has not reached the parent yet.
        case pending
        /// Background mode: the callback started a turn in the parent.
        case delivered
        /// Background mode: accepted into the parent's prompt queue.
        case queued
        /// Background mode: the callback could not be delivered.
        case failed
    }

    var sessionId: String
    var jobId: String
    var parentSessionId: String?
    var reason: Reason
    var detail: String?
    var lastTool: String?
    /// success | failed | cancelled | running
    var lastToolStatus: String?
    var lastToolSummary: String?
    /// No final answer, but the agent did write something before it ended.
    var partialOutputAvailable: Bool = false
    /// The one-shot closing request was sent (see the agent loop).
    var closingAttempted: Bool = false
    var delivery: Delivery?
    var deliveryDetail: String?
    var startedAt: Date
    var endedAt: Date?
    /// [FEAT-261028-04] The run's original `max_minutes`, so a resume after
    /// the app was killed runs on the budget it was delegated with. nil for a
    /// record written before this field existed.
    var budgetMinutes: Int?
    /// [FEAT-261028-04] When the parent was told this run was cut off (the
    /// `interrupted` callback after a restart). Set once; a resumed run gets
    /// a fresh record, so a second kill is reported again.
    var interruptNotifiedAt: Date?
    /// [FIX-261102-13] The run reached the end of its time budget (whether or
    /// not its wrap-up answered), so the parent may carry it on.
    var timeBudgetEnded: Bool?
    /// [FIX-261102-13] What the run had when it was cut off, assembled by the
    /// app (`progressDigest`); the parent reads this in place of an answer.
    var progress: String?
    /// [FIX-261102-13] Minutes of budget this child has had in all its runs,
    /// extensions included, against the total.
    var spentMinutes: Int?
    /// [FEAT-261102-03] What the runs before this one used.
    var priorMinutes: Int?

    var isTerminal: Bool { reason != .running }

    /// [FEAT-261102-03] Minutes this child has used of the total. A run that
    /// answered inside its time counts the time it took: otherwise a child
    /// given 60 min that answered in two could never be sent on. Any other
    /// run counts what it was given.
    var usedMinutes: Int {
        if reason == .completed, timeBudgetEnded != true, let endedAt {
            return (priorMinutes ?? 0) + SubAgentTerminationRules.minutesUsed(seconds: endedAt.timeIntervalSince(startedAt))
        }
        return max(spentMinutes ?? 0, budgetMinutes ?? 0)
    }

    /// [FIX-261102-13] Minutes of the total still open to this child.
    var minutesLeft: Int {
        max(0, SubAgentTerminationRules.totalBudgetMinutes - usedMinutes)
    }

    /// The snake_case fields shared by `sessions-cli status` and the parent's
    /// delegate_task payload.
    func payload() -> [String: Any] {
        let iso = ISO8601DateFormatter()
        var out: [String: Any] = [
            "termination_reason": reason.rawValue,
            "partial_output_available": partialOutputAvailable,
            "closing_attempted": closingAttempted,
        ]
        if timeBudgetEnded == true { out["time_budget_ended"] = true }
        if let detail { out["termination_detail"] = detail }
        if let lastTool { out["last_tool_name"] = lastTool }
        if let lastToolStatus { out["last_tool_status"] = lastToolStatus }
        if let lastToolSummary { out["last_tool_result"] = lastToolSummary }
        if let delivery { out["delivery_state"] = delivery.rawValue }
        if let deliveryDetail { out["delivery_detail"] = deliveryDetail }
        if let endedAt { out["ended_at"] = iso.string(from: endedAt) }
        return out
    }
}

/// What the runner knows when a run ends - the inputs to `classify`.
struct SubAgentRunEnd {
    /// The loop state the runner observed: completed | cancelled | timeout.
    var loopStatus: String
    /// The child's `userDidCancel`. Also true when the RUNNER stopped it for
    /// the budget, since that stop goes through the same `cancel()` - see
    /// `stoppedForTimeout`.
    var userCancelled: Bool = false
    /// [T-subagent-timeout-reason] The runner itself cancelled the child
    /// because the budget and the wrap-up grace ran out
    /// (`helperStoppedForTimeout`). Lets `classify` tell that stop from a
    /// real user / parent Stop, which also sets `userCancelled`.
    var stoppedForTimeout: Bool = false
    /// The time budget ran out (wrap-up requested) at some point in the run.
    var budgetExpired: Bool = false
    /// The child's request error, if its last request failed.
    var errorText: String?
    /// The last assistant row carries text - the deliverable.
    var hasFinalAnswer: Bool
    var lastToolStatus: String?
    /// [FIX-261107-22] Stream stalls in this run (the watchdog cut the request).
    var stallCount: Int = 0
    /// [FIX-261107-22] The silence that counted as a stall, in seconds.
    var stallSeconds: Int = 120
}

enum SubAgentTerminationRules {
    /// How `noAnswerNote` starts - recognised so a note is never taken for
    /// an answer by a later reader (the callback cell, `resolvedStatus`).
    static let noAnswerNotePrefix = "(the agent ended without a final answer"

    /// One transcript row, reduced to what decides "did it end on an answer".
    struct TurnShape {
        var isAssistant: Bool
        var hasText: Bool
        var hasToolUse: Bool
    }

    /// A run has a final answer only when its LAST row is an assistant turn
    /// with text and no tool call. Text written alongside a tool call is
    /// narration ("let me check X"); a run that stops after it - cancelled,
    /// failed, an empty reply - ended mid-task, not on an answer, even though
    /// `lastAssistantText` returns that narration.
    static func endsWithFinalTurn(_ turns: [TurnShape]) -> Bool {
        guard let last = turns.last else { return false }
        return last.isAssistant && last.hasText && !last.hasToolUse
    }
    /// The one place a finished run is named. Order matters: an explicit stop
    /// or cut-off outranks what the transcript looks like, and a final answer
    /// outranks everything that happened before it.
    ///
    /// [T-subagent-timeout-reason] The runner's own budget stop comes first.
    /// It cancels the child through the same `cancel()` as a user Stop, so
    /// `userCancelled` is true for it too, and with cancel checked first a
    /// timed-out run was recorded `cancelled` ("stopped before it finished")
    /// while its card said "Timed out". In the background path the registry
    /// can even close the job as `cancelled` before the runner does, hence
    /// `stoppedForTimeout` and not only `loopStatus`. A Stop by the user or
    /// the parent - also during the wrap-up grace - never sets either, so it
    /// still lands on `.cancelled` below.
    static func classify(_ end: SubAgentRunEnd) -> (reason: SubAgentTermination.Reason, detail: String?) {
        if end.stoppedForTimeout || end.loopStatus == "timeout" {
            return (.timeout, "the time budget and the wrap-up grace ran out")
        }
        if end.loopStatus == "cancelled" || end.userCancelled {
            return (.cancelled, "stopped before it finished")
        }
        if end.hasFinalAnswer { return (.completed, nil) }
        if end.budgetExpired {
            return (.timeout, "the time budget ran out and the wrap-up turn produced no answer")
        }
        let err = end.errorText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // [FIX-261107-22] Before the error text: the run's last request often
        // ends with no error recorded at all, and three stalls in a row were
        // then reported as "the model returned no text".
        if end.stallCount > 0, err.isEmpty || isStallError(err) {
            let times = end.stallCount == 1 ? "once" : "\(end.stallCount) times"
            return (.stalled, "the model's stream stalled \(times) (no data for \(end.stallSeconds) s, so the request was cut off) and the retries ran out")
        }
        if !err.isEmpty {
            return (.modelError, String(err.prefix(300)))
        }
        if end.lastToolStatus == "failed" {
            return (.toolError, "the last tool call failed and the model wrote no answer after it")
        }
        return (.modelError, "the model returned no text")
    }

    /// [FIX-261107-22] The stall watchdog's error texts ("No response from the
    /// server for 120 seconds ..." / "... seconds after the request ...").
    static func isStallError(_ text: String) -> Bool {
        text.contains("No response from the server")
    }

    /// One line for a tool result: whitespace collapsed, capped.
    static func summarize(_ text: String, limit: Int = 300) -> String {
        let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return collapsed.count > limit ? String(collapsed.prefix(limit)) + "…" : collapsed
    }

    /// What the parent reads in `result` when the run left no final answer.
    /// Names the reason and the last tool, so the parent can act on it
    /// (re-delegate narrower, fix the command) without opening the transcript.
    static func noAnswerNote(_ t: SubAgentTermination) -> String {
        var s = noAnswerNotePrefix + " - termination_reason=\(t.reason.rawValue)"
        if let d = t.detail, !d.isEmpty { s += ": \(d)" }
        s += "."
        if let tool = t.lastTool {
            s += " Last tool: \(tool) → \(t.lastToolStatus ?? "unknown")"
            if let r = t.lastToolSummary, !r.isEmpty { s += ": \(r)" }
            s += "."
        }
        if t.partialOutputAvailable { s += " It wrote partial notes before ending; they follow below." }
        s += " " + nextStepAdvice(t) + ")"
        return s
    }

    // MARK: [FIX-261107-22] The way on from a run with no answer

    /// What the parent should do next, by how the run ended. A child that ran
    /// for many turns has gathered material that a fresh delegation would
    /// have to gather again: every ending that can go on recommends resume,
    /// with the correction the ending calls for, and re-delegating is left to
    /// the cases where the same child cannot or should not go on.
    static func nextStepAdvice(_ t: SubAgentTermination) -> String {
        let left = t.minutesLeft
        guard left > 0 else {
            return "It cannot be resumed: its \(totalBudgetMinutes) min total budget is used up. If work remains, delegate only what is left as a new, narrower task and pass on the progress below. Do not repeat what it already did."
        }
        let call = "call subagent_task with action=\"resume\", child_session_id=\"\(t.sessionId)\""
        let budget = "optionally minutes (up to \(left) left of its \(totalBudgetMinutes) min total)"
        let keep = "It goes on in the same session with all its context; do not delegate the same work again from scratch."
        switch t.reason {
        case .timeout:
            return continueAdvice(t)
        case .stalled:
            return "Recommended: resume it with a correction. Its requests stalled while the model was writing, most often a very large tool input such as a whole file in one file_write. \(call), \(budget), and a message telling it to keep every tool call small (write a large file in parts of about 4 KB with file_write append=true, or generate it with a short script) and to carry on from where it stopped. \(keep)"
        case .modelError:
            return "Recommended: resume it. The model request failed; its work so far is kept. \(call), a message (what to do next) and \(budget). If the same failure comes back (provider down, key rejected, model removed), delegate what is left with another model_choice instead. \(keep)"
        case .toolError:
            return "Recommended: resume it with a correction. Its last tool call failed (above) and it wrote nothing after it. \(call), \(budget), and a message saying how to fix or avoid that call. Re-delegate only if the task itself was wrong. \(keep)"
        case .interrupted:
            return "Recommended: resume it as it is: the app was closed or killed under it. \(call) (a message is optional) and \(budget). \(keep)"
        case .cancelled:
            return "It was stopped on purpose. If its work is still needed, \(call) with a message (what to do now) and \(budget); its context is kept."
        case .running, .completed:
            return "Re-delegate with a narrower task or a larger budget rather than reading its transcript."
        }
    }

    // MARK: [FIX-261102-13] Out of time

    /// The total one child may have across its runs (`maxTotalMinutes`).
    static let totalBudgetMinutes = 60
    private static let progressToolSteps = 12
    private static let progressToolChars = 300
    private static let progressTextChars = 3000

    /// Appended to a sub agent's reply its time budget cut off.
    static let timeCutResponseReminder = "<system-reminder>The time budget ran out and cut this response off. Content may be incomplete.</system-reminder>"
    /// In place of "The user cancelled this operation" on a tool the clock stopped.
    static let timeCutToolReminder = "<system-reminder>The time budget ran out and the app stopped this operation. The returned result may be incomplete.</system-reminder>"
    /// What a tool call the model made after the budget ended answers instead of running.
    static let toolNotRunText = "[Not run: your time budget is up, so no new tool calls are started. Write your answer from what you already have.]"

    /// Whether a stop came from the clock. A person's Stop after the clock
    /// stopped a tool is still theirs: only the cut itself overrides it.
    static func stopIsBudget(stoppedForTimeout: Bool, toolStopForBudget: Bool, userDidCancel: Bool) -> Bool {
        stoppedForTimeout || (toolStopForBudget && !userDidCancel)
    }

    /// A child whose last run has not let go of its session: `cancel()` clears
    /// `isProcessing` at once, so a tool that ignores the stop only shows as
    /// the loop that has not returned.
    static func stillStopping(activeLoops: Int, isProcessing: Bool) -> Bool {
        activeLoops > 0 || isProcessing
    }

    enum ResumeBudget: Equatable {
        case minutes(Int)
        case usedUp
        case tooMany(left: Int)
    }

    /// The budget of a run sent on after its time: what was asked, else its
    /// original budget, and never past what is left of the total.
    static func resumeBudget(asked: Int?, original: Int?, left: Int, fallback: Int) -> ResumeBudget {
        guard left > 0 else { return .usedUp }
        if let asked, asked > left { return .tooMany(left: left) }
        return .minutes(max(1, min(asked ?? original ?? fallback, left)))
    }

    /// [FEAT-261102-03] Whole minutes, rounded up, and never none.
    static func minutesUsed(seconds: TimeInterval) -> Int {
        max(1, Int((seconds / 60).rounded(.up)))
    }

    /// [FEAT-261102-03] Minutes left for a finished child with no record: the
    /// time its result reports, else what it was given.
    static func minutesLeftWithoutRecord(elapsedSeconds: Int?, budget: Int?, fallback: Int) -> Int {
        let used = elapsedSeconds.map { minutesUsed(seconds: TimeInterval($0)) } ?? budget ?? fallback
        return max(0, totalBudgetMinutes - used)
    }

    /// [FEAT-261102-03] The parent block holds an answer or a timed-out run's
    /// progress, which a run that goes on must not replace. A stopped or
    /// failed run's block keeps being replaced by what follows it.
    static func holdsFinalResult(payloadStatus: String?) -> Bool {
        ["completed", "timeout", "no_deliverable"].contains(payloadStatus ?? "")
    }

    /// The parent's way on from a run the clock ended.
    static func continueAdvice(_ t: SubAgentTermination) -> String {
        let left = t.minutesLeft
        guard left > 0 else {
            return "It timed out and cannot be continued: its \(totalBudgetMinutes) min total budget is used up. Delegate what is left as a new, narrower task."
        }
        return "It timed out and can be continued: call subagent_task with action=\"resume\", child_session_id=\"\(t.sessionId)\", message (what to do next) and optionally minutes (up to \(left) left of its total budget). The same sub agent goes on with all its context. Do not delegate the same work again from scratch."
    }

    /// One tool call of a run, for `progressDigest`.
    struct ToolStep {
        /// `name "title"`.
        var name: String
        /// success | failed | cancelled | running
        var status: String
        var output: String
    }

    /// Drop the `<system-reminder>` notes the app adds to tool results and cut
    /// replies: they talk to the model that made the call.
    static func stripReminders(_ text: String) -> String {
        var out = "", rest = Substring(text)
        while let open = rest.range(of: "<system-reminder>") {
            out += rest[..<open.lowerBound]
            guard let close = rest[open.upperBound...].range(of: "</system-reminder>") else { return out }
            rest = rest[close.upperBound...]
        }
        return out + rest
    }

    /// "Progress up to the cut-off": made here from what the run left, so it
    /// needs nothing from the model or from any tool and exists whatever the
    /// child was doing when the clock ended it.
    static func progressDigest(steps: [ToolStep], turns: Int, texts: [String]) -> String {
        func n(_ statuses: String...) -> Int { steps.filter { statuses.contains($0.status) }.count }
        var lines = [
            "--- Progress up to the cut-off (assembled by the app from the run; the agent did not write this) ---",
            "Steps: \(turns) turns, \(steps.count) tool calls (\(n("success")) done, \(n("failed")) failed, \(n("running", "cancelled")) unfinished).",
        ]
        let written = texts.map { stripReminders($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !written.isEmpty {
            let joined = written.joined(separator: "\n")
            lines.append("What it wrote:")
            lines.append(joined.count > progressTextChars ? "…" + joined.suffix(progressTextChars) : joined)
        }
        if !steps.isEmpty {
            let shown = steps.suffix(progressToolSteps)
            lines.append("Tool calls (the last \(shown.count) of \(steps.count)):")
            for s in shown {
                guard s.status != "running" else { lines.append("- \(s.name) → unfinished, no result"); continue }
                let word = s.status == "cancelled" ? "unfinished" : s.status
                lines.append("- \(s.name) → \(word): \(summarize(stripReminders(s.output), limit: progressToolChars))")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// A cut-off run's `result`: the note, the way on and the digest (which
    /// holds the partial text), or nil when the run has no digest.
    static func resultWithProgress(_ resultText: String, _ t: SubAgentTermination) -> String? {
        guard let progress = t.progress else { return nil }
        return noAnswerNote(t) + "\n" + progress
    }
}

/// Persisted records, keyed by child session id. Main-actor: every writer
/// (HelperRunner, the job registry) and reader (sessions-cli) is.
@MainActor
final class SubAgentTerminationStore {
    static let shared = SubAgentTerminationStore(fileURL: SubAgentTerminationStore.defaultURL)
    /// Oldest records are dropped past this; a record is ~0.5 KB.
    static let capacity = 500
    nonisolated static var defaultURL: URL? {
        AppDirectories.library
            .appendingPathComponent("subagent_terminations.json")
    }

    private let fileURL: URL?
    private var records: [String: SubAgentTermination] = [:]

    init(fileURL: URL?) {
        self.fileURL = fileURL
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: SubAgentTermination].self, from: data) {
            records = decoded
        }
    }

    func record(for sessionId: String) -> SubAgentTermination? { records[sessionId] }

    /// A run started (or a resumed run restarted) in `sessionId`.
    func begin(sessionId: String, jobId: String, parentSessionId: String?,
               budgetMinutes: Int? = nil, now: Date = Date()) {
        if let old = records[sessionId], old.jobId == jobId, old.reason == .running { return }
        // [FEAT-261028-04] A resumed run keeps the original budget on record.
        let budget = budgetMinutes ?? records[sessionId]?.budgetMinutes
        let used = records[sessionId]?.usedMinutes
        var t = SubAgentTermination(sessionId: sessionId, jobId: jobId,
                                    parentSessionId: parentSessionId,
                                    reason: .running, startedAt: now)
        t.budgetMinutes = budget
        // [FIX-261102-13] What the child has had so far stays counted.
        t.spentMinutes = used
        t.priorMinutes = used   // [FEAT-261102-03]
        records[sessionId] = t
        save()
    }

    /// [FIX-261102-13] The child `jobId` (or its prefix) ran in, for a job the
    /// in-memory registry no longer has.
    func childOfJob(parentSessionId: String, jobId: String) -> String? {
        records.values.first { $0.parentSessionId == parentSessionId && $0.jobId.hasPrefix(jobId) }?.sessionId
    }

    /// Store a finished run. Keeps the start time and any delivery state an
    /// earlier write already recorded for the same job.
    func end(_ t: SubAgentTermination) {
        var t = t
        if let old = records[t.sessionId] {
            if t.budgetMinutes == nil { t.budgetMinutes = old.budgetMinutes }
            if old.jobId == t.jobId {
                t.startedAt = old.startedAt
                t.priorMinutes = old.priorMinutes
                if t.delivery == nil { t.delivery = old.delivery; t.deliveryDetail = old.deliveryDetail }
            }
        }
        records[t.sessionId] = t
        save()
    }

    /// Background callback progress. No-op for sessions without a record (a
    /// scheduled child-of-current job is not a delegate_task run).
    func setDelivery(sessionId: String, _ delivery: SubAgentTermination.Delivery, detail: String? = nil) {
        guard var t = records[sessionId] else { return }
        t.delivery = delivery
        t.deliveryDetail = detail
        records[sessionId] = t
        save()
    }

    /// [FEAT-261028-04] Mark `sessionId`'s interrupted run as reported to its
    /// parent. True only the first time, so the notice is sent once even if
    /// the parent is loaded again before anyone acts on it.
    func markInterruptNotified(sessionId: String, now: Date = Date()) -> Bool {
        guard var t = records[sessionId], t.reason == .interrupted, t.interruptNotifiedAt == nil else { return false }
        t.interruptNotifiedAt = now
        records[sessionId] = t
        save()
        return true
    }

    /// The record as it should be reported now. A record still `running`
    /// whose run is not alive was cut off without an ending path - the app
    /// was killed or suspended mid-run - and is rewritten as `interrupted`.
    func resolved(sessionId: String, isLive: Bool, now: Date = Date()) -> SubAgentTermination? {
        guard var t = records[sessionId] else { return nil }
        if t.reason == .running, !isLive {
            t.reason = .interrupted
            t.detail = "the run stopped without reaching an ending (app killed or suspended)"
            t.endedAt = now
            records[sessionId] = t
            save()
        }
        return t
    }

    private func save() {
        if records.count > Self.capacity {
            let drop = records.values.sorted { $0.startedAt < $1.startedAt }.prefix(records.count - Self.capacity)
            for t in drop { records[t.sessionId] = nil }
        }
        guard let fileURL, let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
// END SubAgentTerminationCore

// BEGIN SubAgentBudgetClock
/// [FEAT-261028-04] A sub agent run's wall-clock budget, as a value the
/// runner ticks once a second.
///
/// The budget used to be a fixed number at each use site (a `Date()` compare
/// in the wait loop, one `Task.sleep(minutes)` in background mode), so nothing
/// could move it. Holding it here lets the parent extend a run, lets a
/// wait-to-background conversion keep the clock it already had (it used to
/// start a fresh full budget), and gives every platform the same rules:
///
///   - shortly before the deadline: `.warn`, once per deadline;
///   - at the deadline: `.askWrapUp` (one tool-less turn for the deliverable);
///   - 20 s into the wrap-up: `.stopTool` if the child is stuck in a tool;
///   - 90 s into the wrap-up: `.cancel`.
///
/// `extend` works up to the cancel, including inside the wrap-up grace: it
/// pulls the run back to running and arms the warning again for the new
/// deadline. Kept byte-identical in behaviour with Android's
/// `SubAgentBudgetClock` and Windows' `agents::budget::BudgetClock`.
struct SubAgentBudgetClock: Equatable {
    static let maxTotalMinutes = 60
    static let maxExtensions = 5
    static let maxExtendMinutes = 30
    static let wrapUpGrace: TimeInterval = 90
    static let wrapUpToolPatience: TimeInterval = 20
    static let warnLeadMin: TimeInterval = 15
    static let warnLeadMax: TimeInterval = 60
    static let warnLeadFraction = 0.2

    enum Action: Equatable { case none, warn, askWrapUp, stopTool, cancel }

    enum ExtendError: String, Error {
        case invalidMinutes = "invalid_minutes"
        case budgetCap = "budget_cap"
        case extensionCap = "extension_cap"
        /// [FIX-261102-13] The run was stopped for time; resume goes on from there.
        case cutOff = "cut_off"
    }

    let initialMinutes: Int
    let startedAt: Date
    private(set) var extendedMinutes = 0
    private(set) var extensions = 0
    /// Start of the stretch that ends at `deadline`: the run start, or the
    /// last extension. The warning lead is a share of it.
    private(set) var segmentStart: Date
    private(set) var deadline: Date
    /// The deadline the warning was sent for; a new deadline warns again.
    private(set) var warnedFor: Date?
    private(set) var wrapUpAskedAt: Date?
    private(set) var toolStopped = false
    /// [FIX-261102-13] The run was stopped for time; nothing can bring it back.
    private(set) var isCut = false
    /// [FIX-261102-13] Minutes the same child already had in the runs before
    /// this one: a continued run shares the total cap.
    var priorMinutes = 0

    init(minutes: Int, startedAt: Date) {
        initialMinutes = minutes
        self.startedAt = startedAt
        segmentStart = startedAt
        deadline = startedAt.addingTimeInterval(TimeInterval(minutes * 60))
    }

    var totalMinutes: Int { initialMinutes + extendedMinutes }
    var isWrappingUp: Bool { wrapUpAskedAt != nil }
    /// [FIX-261102-13] This run's budget plus the runs before it.
    var lifetimeMinutes: Int { priorMinutes + totalMinutes }

    /// [FIX-261102-13] The watcher is about to stop the run. False when an
    /// extension got in after the tick that asked for this: the run goes on.
    mutating func markCut() -> Bool {
        guard wrapUpAskedAt != nil else { return false }
        isCut = true
        return true
    }

    /// [FIX-261102-13] A tool call that comes back after the deadline is not
    /// started; an extension that has not reached the loop yet lifts this.
    static func skipsTool(wrapUpRequested: Bool, wrapUpRevoked: Bool) -> Bool {
        wrapUpRequested && !wrapUpRevoked
    }

    /// [FIX-261102-13] At `.stopTool`: the child is still waiting on a model
    /// call from before the deadline, which may think past the grace. Stop
    /// waiting. The wrap-up turn has the whole grace, and a turn already
    /// writing text runs on, as it may be the answer.
    static func cutsModelWait(_ action: Action, awaitingModel: Bool) -> Bool {
        action == .stopTool && awaitingModel
    }

    func timeLeft(now: Date) -> TimeInterval { max(0, deadline.timeIntervalSince(now)) }

    /// About a minute; a fifth of a short stretch, never under 15 s.
    static func warnLead(segment: TimeInterval) -> TimeInterval {
        min(warnLeadMax, max(warnLeadMin, segment * warnLeadFraction))
    }

    var warnLead: TimeInterval { Self.warnLead(segment: deadline.timeIntervalSince(segmentStart)) }

    mutating func tick(now: Date) -> Action {
        if let asked = wrapUpAskedAt {
            let waited = now.timeIntervalSince(asked)
            if waited >= Self.wrapUpGrace { return .cancel }
            if waited >= Self.wrapUpToolPatience, !toolStopped {
                toolStopped = true
                return .stopTool
            }
            return .none
        }
        if now >= deadline {
            wrapUpAskedAt = now
            return .askWrapUp
        }
        if warnedFor != deadline, deadline.timeIntervalSince(now) <= warnLead {
            warnedFor = deadline
            return .warn
        }
        return .none
    }

    /// Add `minutes` to the budget. Inside the wrap-up grace (deadline
    /// passed) the new stretch is counted from now, so the grace already
    /// spent is not taken out of it.
    mutating func extend(minutes: Int, now: Date) -> Result<Date, ExtendError> {
        guard !isCut else { return .failure(.cutOff) }
        guard (1...Self.maxExtendMinutes).contains(minutes) else { return .failure(.invalidMinutes) }
        guard extensions < Self.maxExtensions else { return .failure(.extensionCap) }
        guard lifetimeMinutes + minutes <= Self.maxTotalMinutes else { return .failure(.budgetCap) }
        extensions += 1
        extendedMinutes += minutes
        let base = max(deadline, now)
        segmentStart = now
        deadline = base.addingTimeInterval(TimeInterval(minutes * 60))
        wrapUpAskedAt = nil
        toolStopped = false
        return .success(deadline)
    }

    /// Minutes the parent may still add.
    var extendableMinutes: Int {
        extensions >= Self.maxExtensions ? 0 : min(Self.maxExtendMinutes, max(0, Self.maxTotalMinutes - lifetimeMinutes))
    }

    /// "45s" / "1m05s".
    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded()))
        return s >= 60 ? "\(s / 60)m\(String(format: "%02d", s % 60))s" : "\(s)s"
    }
}
// END SubAgentBudgetClock

extension AIChatViewModel {
    /// The wire name of a tool block, as the model calls the tool.
    static func toolWireName(_ kind: AssistantBlockKind) -> String {
        switch kind {
        case .shellTool: "shell_execute"
        case .fileReadTool: "file_read"
        case .fileWriteTool: "file_write"
        case .fileEditTool: "file_edit"
        case .browserTool: "browser_use"
        case .readImageTool: "read_image"
        case .memoryTool(let a): a
        case .delegateTool: SubAgentDefinition.toolName
        case .userAskTool: UserAskTool.name
        default: "other"
        }
    }

    /// The child's last tool call: "name \"title\"", its status word and a
    /// one-line summary of its result.
    static func lastToolSnapshot(of child: AIChatViewModel) -> (name: String, status: String, summary: String)? {
        for msg in child.messages.reversed() where msg.role == .assistant {
            guard let block = msg.blocks.last(where: { $0.toolStatus != nil }), let status = block.toolStatus else { continue }
            let word: String
            var text = block.content
            switch status {
            case .success: word = "success"
            case .failed(let message):
                word = "failed"
                if !message.isEmpty, !text.contains(message) { text = message + " " + text }
            case .cancelled: word = "cancelled"
            case .running, .streaming: word = "running"
            }
            var name = toolWireName(block.kind)
            let title = block.toolSummary ?? block.toolDescription
            if !title.isEmpty { name += " \"\(SubAgentTerminationRules.summarize(title, limit: 80))\"" }
            return (name, word, SubAgentTerminationRules.summarize(text))
        }
        return nil
    }

    /// [FIX-261102-13] Every tool call of the run, in order. From the live
    /// transcript, not the store: a tool that ignored the stop has no row yet,
    /// and the cut's own write may still be in flight.
    static func progressSteps(of child: AIChatViewModel) -> [SubAgentTerminationRules.ToolStep] {
        var steps: [SubAgentTerminationRules.ToolStep] = []
        for msg in child.messages where msg.role == .assistant {
            for block in msg.blocks {
                guard let status = block.toolStatus, block.content != SubAgentTerminationRules.toolNotRunText else { continue }
                let word: String
                switch status {
                case .success: word = "success"
                case .failed: word = "failed"
                case .cancelled: word = "cancelled"
                case .running, .streaming: word = "running"
                }
                var name = toolWireName(block.kind)
                let title = block.toolSummary ?? block.toolDescription
                if !title.isEmpty { name += " \"\(SubAgentTerminationRules.summarize(title, limit: 80))\"" }
                steps.append(.init(name: name, status: word, output: block.content))
            }
        }
        return steps
    }

    /// [FIX-261102-13] The text blocks the run wrote, in order.
    static func writtenTexts(of child: AIChatViewModel) -> [String] {
        child.messages.filter { $0.role == .assistant }.flatMap(\.blocks).compactMap { block in
            if case .text = block.kind { return block.content }
            return nil
        }
    }

    /// [FIX-261102-13] A wrap-up that answered is a run the clock ended too; a
    /// cut-off one says this in its result already.
    static func continueOptions(_ t: SubAgentTermination?) -> String? {
        guard let t, t.timeBudgetEnded == true, t.reason == .completed else { return nil }
        return SubAgentTerminationRules.continueAdvice(t)
    }

    /// Classify a finished helper run, store it on the child session and
    /// return it for the parent payload.
    @discardableResult
    static func recordHelperTermination(child: AIChatViewModel, childId: String, jobId: String,
                                        parentSessionId: String?, loopStatus: String,
                                        budgetExpired: Bool, spentMinutes: Int?, resultText: String,
                                        delivery: SubAgentTermination.Delivery) -> SubAgentTermination {
        let shapes = child.agentHistory.map { m in
            SubAgentTerminationRules.TurnShape(
                isAssistant: m.role == .assistant,
                hasText: m.parts.contains { if case .text(let s) = $0 { return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }; return false },
                hasToolUse: m.parts.contains { if case .toolUse = $0 { return true }; return false })
        }
        let hasFinal = Self.isFinalAnswer(resultText) && SubAgentTerminationRules.endsWithFinalTurn(shapes)
        let tool = lastToolSnapshot(of: child)
        // [FIX-261107-22] A failed request's error is shown on the assistant
        // row, not in errorMessage: without it an HTTP 400 was reported as
        // "the model returned no text" (vphone, mock provider).
        let runError = child.errorMessage
            ?? child.messages.last(where: { $0.role == .assistant })?.error
        let (reason, detail) = SubAgentTerminationRules.classify(SubAgentRunEnd(
            loopStatus: loopStatus, userCancelled: child.userDidCancel,
            stoppedForTimeout: child.helperStoppedForTimeout, budgetExpired: budgetExpired,
            errorText: runError, hasFinalAnswer: hasFinal, lastToolStatus: tool?.status,
            stallCount: child.helperStallCount, stallSeconds: child.helperStallSeconds))
        var t = SubAgentTermination(sessionId: childId, jobId: jobId, parentSessionId: parentSessionId,
                                    reason: reason, startedAt: Date())
        t.detail = detail
        t.lastTool = tool?.name
        t.lastToolStatus = tool?.status
        t.lastToolSummary = tool?.summary
        t.partialOutputAvailable = reason != .completed && !resultText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        t.closingAttempted = child.helperClosingAttempted
        // [FIX-261102-13] The clock ended this run. A wrap-up that answered is
        // the deliverable and goes back word for word; anything else goes back
        // as what the run left, which takes neither the model nor a tool.
        if budgetExpired || child.helperStoppedForTimeout { t.timeBudgetEnded = true }
        t.spentMinutes = spentMinutes
        // [FIX-261107-22] Every ending without an answer, not only the clock's:
        // a run that failed or stalled after twenty turns came back with
        // nothing at all, and its findings were only in its transcript.
        if reason != .completed {
            t.progress = SubAgentTerminationRules.progressDigest(steps: progressSteps(of: child),
                                                                 turns: child.sessionTokenStats.loopCount,
                                                                 texts: writtenTexts(of: child))
            t.lastToolSummary = t.lastToolSummary.map { SubAgentTerminationRules.summarize(SubAgentTerminationRules.stripReminders($0)) }
        }
        t.delivery = delivery
        t.endedAt = Date()
        SubAgentTerminationStore.shared.end(t)
        logger.info("[subagent_term] child=\(childId.prefix(8)) job=\(jobId.prefix(8)) reason=\(reason.rawValue) lastTool=\(tool?.name ?? "-")/\(tool?.status ?? "-") partial=\(t.partialOutputAvailable) closing=\(t.closingAttempted)")
        return t
    }

    /// True when `text` can be the agent's own final answer: not empty, and
    /// not one of the app's "there is no answer" texts - the labelled earlier
    /// line `lastAssistantText` falls back to, `noAnswerNote`, or
    /// `emptyResultNote`.
    nonisolated static func isFinalAnswer(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        let notes = [AgentJobRegistry.noFinalAnswerLabel, SubAgentTerminationRules.noAnswerNotePrefix,
                     "(the agent ended with status "]
        return !notes.contains { t.hasPrefix($0) }
    }

    /// The parent's `result` for a finished run: the answer itself, or the
    /// termination note followed by whatever partial text exists.
    static func helperResultText(_ resultText: String, termination t: SubAgentTermination) -> String {
        if t.reason == .completed { return resultText }
        if let withProgress = SubAgentTerminationRules.resultWithProgress(resultText, t) { return withProgress }
        let note = SubAgentTerminationRules.noAnswerNote(t)
        let partial = resultText.trimmingCharacters(in: .whitespacesAndNewlines)
        return partial.isEmpty ? note : note + "\n" + partial
    }
}
