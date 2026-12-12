import SwiftUI

// [T-scheduled-task-detail] BEGIN scheduled-task-detail-model
// Foundation-only, so the standalone test can compile this section as is.

/// Where a scheduled task stands. Deliberately has no "interrupted": that
/// word belongs to agent runs, and a scheduled fire is not one.
enum ScheduledTaskStatus: Equatable {
    case waiting, running, disabled, cancelled, failed, timedOut, completed, stopped
}

/// The trigger, recovered from `AgentJobTrigger.logLabel` (the envelope's
/// `trigger` attribute) when the live job is gone.
enum ScheduledTriggerSpec: Equatable {
    case loop(interval: TimeInterval, count: Int?)
    case once(after: TimeInterval)
    case cron(hour: Int, minute: Int, days: [Int])
    case immediate
    case onCompletion(jobPrefix: String)
    case raw(String)

    /// Parses `loop(60s×30)`, `loop(60s×∞)`, `once(+300s)`,
    /// `cron(9:05 days=[2, 4])`, `immediate`, `onCompletion(ab12cd34)`.
    static func parse(label: String) -> ScheduledTriggerSpec {
        let s = label.trimmingCharacters(in: .whitespaces)
        func inner(_ prefix: String) -> String? {
            guard s.hasPrefix(prefix + "("), s.hasSuffix(")") else { return nil }
            return String(s.dropFirst(prefix.count + 1).dropLast())
        }
        if s == "immediate" { return .immediate }
        if let body = inner("loop") {
            let parts = body.components(separatedBy: "×")
            guard parts.count == 2, parts[0].hasSuffix("s"),
                  let interval = TimeInterval(parts[0].dropLast()) else { return .raw(s) }
            return .loop(interval: interval, count: Int(parts[1]))
        }
        if let body = inner("once") {
            guard body.hasPrefix("+"), body.hasSuffix("s"),
                  let after = TimeInterval(body.dropFirst().dropLast()) else { return .raw(s) }
            return .once(after: after)
        }
        if let body = inner("cron") {
            let halves = body.components(separatedBy: " days=")
            let hm = halves[0].components(separatedBy: ":")
            guard hm.count == 2, let h = Int(hm[0]), let m = Int(hm[1]) else { return .raw(s) }
            var days: [Int] = []
            if halves.count == 2 {
                days = halves[1].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                    .split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            }
            return .cron(hour: h, minute: m, days: days.sorted())
        }
        if let body = inner("onCompletion") { return .onCompletion(jobPrefix: body) }
        return .raw(s)
    }

    /// Fires more than once (loop / cron).
    var isRepeating: Bool {
        switch self {
        case .loop, .cron: return true
        case .raw(let s): return s.hasPrefix("loop") || s.hasPrefix("cron")
        default: return false
        }
    }

    /// Total planned runs, when bounded.
    var totalCount: Int? {
        if case .loop(_, let count) = self { return count }
        return nil
    }
}

/// One row of the run history.
struct ScheduledFireRow: Equatable {
    var index: Int?
    var at: Date
    var sessionId: String?
    /// true delivered, false delivery failed, nil unknown.
    var ok: Bool?
    /// Runs coalesced into this one while the chat was busy.
    var coalesced: Int
    /// The run whose card was tapped.
    var isCurrent: Bool
    /// Landed in another session than the one the page was opened from.
    var isOtherSession: Bool
    /// Being processed right now.
    var isRunning: Bool
}

enum ScheduledTaskDetailModel {
    /// The live job, reduced to what the status needs. nil when the job is no
    /// longer in memory (app relaunched).
    struct LiveJob: Equatable {
        /// `AgentJobState.rawValue`.
        var state: String
        var isEnabled: Bool
        /// A run of this job is being processed right now.
        var isProcessingNow: Bool
    }

    /// See the status table in the design (§4). Never produces "interrupted".
    static func status(live: LiveJob?, envelopeRemaining: Int?, trigger: ScheduledTriggerSpec) -> ScheduledTaskStatus {
        if let live {
            switch live.state {
            case "cancelled": return .cancelled
            case "failed": return .failed
            case "timeout": return .timedOut
            case "done": return .completed
            default: break
            }
            if !live.isEnabled { return .disabled }
            if live.isProcessingNow || live.state == "running" { return .running }
            return .waiting
        }
        if !trigger.isRepeating || envelopeRemaining == 0 { return .completed }
        return .stopped
    }

    /// The prompt as written, without the machine prefixes the runner adds to
    /// every run: `[Scheduled task "…" · fire …]` and the preset-tool note
    /// `[This task's first step already ran for you: …]`.
    static func cleanPrompt(_ body: String) -> String {
        var s = body
        for prefix in ["[Scheduled task \"", "[This task's first step already ran for you:"] {
            let trimmed = s.drop(while: { $0 == "\n" || $0 == " " })
            guard trimmed.hasPrefix(prefix), let end = trimmed.firstIndex(of: "]") else { continue }
            s = String(trimmed[trimmed.index(after: end)...])
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "also fired 3 more times" → 3.
    static func coalescedCount(in text: String) -> Int {
        guard let r = text.range(of: #"also fired (\d+) more time"#, options: .regularExpression) else { return 0 }
        let digits = text[r].filter(\.isNumber)
        return Int(digits) ?? 0
    }

    struct PersistedFire: Equatable {
        var index: Int?
        var at: Date
        var sessionId: String
        var coalesced: Int
    }

    struct MemoryFire: Equatable {
        var index: Int
        var at: Date
        var sessionId: String?
        var ok: Bool?
    }

    /// Merge both sources into one row per run, newest first. Indexed runs are
    /// unique by index (persisted session/time win, memory supplies `ok`);
    /// un-indexed persisted runs (once / on-completion) are kept as they are.
    static func mergeHistory(persisted: [PersistedFire], memory: [MemoryFire],
                             currentIndex: Int?, hostSessionId: String?,
                             runningIndex: Int?) -> [ScheduledFireRow] {
        var byIndex: [Int: ScheduledFireRow] = [:]
        var unindexed: [ScheduledFireRow] = []
        func other(_ sid: String?) -> Bool {
            guard let sid, let host = hostSessionId else { return false }
            return sid != host
        }
        for p in persisted {
            let row = ScheduledFireRow(index: p.index, at: p.at, sessionId: p.sessionId, ok: nil,
                                       coalesced: p.coalesced, isCurrent: false,
                                       isOtherSession: other(p.sessionId), isRunning: false)
            if let i = p.index {
                if let existing = byIndex[i], existing.at >= p.at { continue }
                byIndex[i] = row
            } else {
                unindexed.append(row)
            }
        }
        for m in memory {
            if var row = byIndex[m.index] {
                row.ok = m.ok
                if row.sessionId == nil { row.sessionId = m.sessionId; row.isOtherSession = other(m.sessionId) }
                byIndex[m.index] = row
            } else {
                byIndex[m.index] = ScheduledFireRow(index: m.index, at: m.at, sessionId: m.sessionId, ok: m.ok,
                                                    coalesced: 0, isCurrent: false,
                                                    isOtherSession: other(m.sessionId), isRunning: false)
            }
        }
        var rows = Array(byIndex.values) + unindexed
        for i in rows.indices {
            if let idx = rows[i].index {
                rows[i].isCurrent = idx == currentIndex
                rows[i].isRunning = idx == runningIndex
            }
        }
        rows.sort { a, b in
            switch (a.index, b.index) {
            case let (x?, y?) where x != y: return x > y
            default: return a.at > b.at
            }
        }
        return rows
    }
}
// [T-scheduled-task-detail] END scheduled-task-detail-model

// MARK: - Presentation

/// Amber accent shared with the chat card (`AgentCallbackCellView` uses
/// `.orange` for `kind == .scheduled`).
enum ScheduledAccent {
    static let color = Color.orange
    static let icon = "calendar.badge.clock"
}

// [T-scheduled-banner] BEGIN scheduled-banner-model
/// One live scheduled job, as the chat's top banner sees it. Foundation-only:
/// MinisTests/Standalone/ScheduledBannerTests.swift compiles this block.
struct ScheduledBannerJob: Equatable {
    let id: String
    let title: String
    /// Next planned fire; nil for an on-completion job (it waits on another).
    let nextFireAt: Date?
    /// Where the wait the progress ring measures began: one interval before
    /// the next fire for a loop, else the last fire, else the job's creation.
    let windowStart: Date
    /// Fires left including the next one; nil when unbounded / not counted.
    let remaining: Int?
    /// A run of this job is being processed right now.
    let isFiringNow: Bool
    /// [T-sched-pill-count] Runs already fired or skipped.
    var runsDone: Int = 0
    /// Planned runs in all (a counted loop); nil when unbounded / unknown.
    var runTotal: Int? = nil
    /// Runs more than once (loop / cron): only those show a run counter.
    var repeats: Bool = false
}

enum ScheduledBannerModel {
    enum Phase: Equatable {
        /// Waiting for the next fire: countdown.
        case countdown
        /// A fire of this job is running in the chat right now.
        case running
        /// An on-completion job: no time to count down to.
        case waiting
    }

    struct State: Equatable {
        let job: ScheduledBannerJob
        let phase: Phase
        /// The conversation's other live scheduled jobs ("+N more").
        let others: Int
    }

    /// Which job the banner shows. A job running right now wins (the chat is
    /// visibly busy with it); otherwise the soonest next fire; an on-completion
    /// job only when nothing has a time. nil hides the banner.
    static func state(_ jobs: [ScheduledBannerJob]) -> State? {
        guard !jobs.isEmpty else { return nil }
        let others = jobs.count - 1
        if let firing = jobs.filter(\.isFiringNow).sorted(by: soonestFirst).first {
            return State(job: firing, phase: .running, others: others)
        }
        if let next = jobs.filter({ $0.nextFireAt != nil }).sorted(by: soonestFirst).first {
            return State(job: next, phase: .countdown, others: others)
        }
        let waiting = jobs.sorted { ($0.title, $0.id) < ($1.title, $1.id) }
        return State(job: waiting[0], phase: .waiting, others: others)
    }

    private static func soonestFirst(_ a: ScheduledBannerJob, _ b: ScheduledBannerJob) -> Bool {
        let ta = a.nextFireAt ?? .distantFuture, tb = b.nextFireAt ?? .distantFuture
        return ta != tb ? ta < tb : a.id < b.id
    }

    /// "00:48" / "12:05" / "59:59", seconds rounded up so it never shows
    /// 00:00 while a fire is still a moment away. nil from an hour up: the
    /// pill is a short clock, so the caller writes a coarse "1h 5m" / "1d 3h"
    /// instead of a wider h:mm:ss.
    static func countdown(_ seconds: TimeInterval) -> String? {
        let s = max(0, Int(seconds.rounded(.up)))
        guard s < 3600 else { return nil }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// Share of the wait already elapsed, 0...1: the ring fills up toward the
    /// fire. 0 without a next fire.
    static func progress(_ job: ScheduledBannerJob, now: Date) -> Double {
        guard let end = job.nextFireAt else { return 0 }
        let total = end.timeIntervalSince(job.windowStart)
        guard total > 0 else { return 1 }
        return min(1, max(0, now.timeIntervalSince(job.windowStart) / total))
    }

    /// [T-sched-pill-count] The pill's run counter: "2/30" (this run of a
    /// counted loop), "#7" (unbounded loop / cron), nil for a one-shot.
    /// "This run" is the one counting down, or the one in progress.
    static func runNumber(_ job: ScheduledBannerJob, running: Bool) -> Int? {
        guard job.repeats else { return nil }
        let n = running ? max(1, job.runsDone) : job.runsDone + 1
        return job.runTotal.map { min(n, $0) } ?? n
    }

    static func runCounter(_ job: ScheduledBannerJob, running: Bool) -> String? {
        guard let n = runNumber(job, running: running) else { return nil }
        if let total = job.runTotal { return "\(n)/\(total)" }
        return "#\(n)"
    }

    // [T-sched-pill-menu] The pill's long-press menu.

    /// "Hide this countdown" covers the jobs live when it was chosen: the pill
    /// stays hidden while every live job is one of them, and comes back as
    /// soon as a job it has not seen appears.
    static func isDismissed(live: Set<String>, hidden: Set<String>) -> Bool {
        !live.isEmpty && live.isSubset(of: hidden)
    }

    enum SkipPlan: Equatable {
        /// Re-arm at `at`, with the loop's runs left after the skipped one.
        case rearm(at: Date, remaining: Int?)
        /// Nothing follows the skipped run: the job ends.
        case cancel
    }

    /// "Skip next run". `following` gives the run after a given one (a loop
    /// adds its interval, a cron finds its next day; nil for a one-shot).
    /// The skipped run counts against a loop's `remaining`.
    static func skipPlan(next: Date?, remaining: Int?, following: (Date) -> Date?) -> SkipPlan {
        guard let next else { return .cancel }
        if let remaining, remaining <= 1 { return .cancel }
        guard let after = following(next) else { return .cancel }
        return .rearm(at: after, remaining: remaining.map { $0 - 1 })
    }
}
// [T-scheduled-banner] END scheduled-banner-model

/// Everything the page shows, gathered once on appear and refreshed each
/// second for the countdown / status.
@MainActor
final class ScheduledTaskDetailStore: ObservableObject {
    let callback: AgentCallback
    let hostSessionId: String?

    @Published private(set) var history: [ScheduledFireRow] = []
    @Published private(set) var otherSessionTitles: [String: String] = [:]
    @Published private(set) var historyLoaded = false
    private var persisted: [ScheduledTaskDetailModel.PersistedFire] = []

    init(callback: AgentCallback, hostSessionId: String?) {
        self.callback = callback
        self.hostSessionId = hostSessionId
    }

    var job: AgentJob? { AgentJobRegistry.shared.job(id: callback.jobId) }

    var trigger: ScheduledTriggerSpec {
        if let job {
            switch job.trigger {
            case .loop(let i, let c): return .loop(interval: i, count: c)
            case .once(let a): return .once(after: a)
            case .cron(let h, let m, let d, _, _): return .cron(hour: h, minute: m, days: d.sorted())
            case .immediate: return .immediate
            case .onCompletion(let id): return .onCompletion(jobPrefix: String(id.prefix(8)))
            }
        }
        return .parse(label: callback.triggerLabel ?? "")
    }

    /// A run of this job is being processed now: a child run is running, or
    /// the session of the latest run is busy AND its last user turn is this
    /// job's envelope (so an unrelated reply in the same chat does not count).
    var isProcessingNow: Bool {
        guard let job else { return false }
        return Self.isProcessingNow(job)
    }

    /// `isProcessingNow` for any job — shared with the chat banner
    /// ([T-scheduled-banner]), which must agree with this page on it.
    static func isProcessingNow(_ job: AgentJob) -> Bool {
        if job.state == .running { return true }
        guard let sid = job.runSessionId,
              let vm = ViewModelCache.shared.get(for: sid), vm.isProcessing,
              let lastUser = vm.messages.last(where: { $0.role == .user }),
              let cb = lastUser.agentCallback else { return false }
        return cb.kind == .scheduled && cb.jobId == job.id
    }

    var status: ScheduledTaskStatus {
        let live = job.map {
            ScheduledTaskDetailModel.LiveJob(state: $0.state.rawValue, isEnabled: $0.isEnabled,
                                             isProcessingNow: isProcessingNow)
        }
        return ScheduledTaskDetailModel.status(live: live, envelopeRemaining: callback.remaining, trigger: trigger)
    }

    var name: String { job.map { $0.label ?? $0.title } ?? callback.title }

    var firedCount: Int? {
        if let job { return job.firedCount }
        return callback.fireIndex
    }

    var remaining: Int? { job?.remaining ?? callback.remaining }

    var nextFireAt: Date? {
        if let job {
            guard job.isEnabled, job.state == .pending || job.state == .running else { return nil }
            return job.nextFireAt.flatMap { $0 > Date() ? $0 : nil }
        }
        return nil
    }

    var prompt: String {
        if let p = job?.prompt, !p.isEmpty { return p }
        return ScheduledTaskDetailModel.cleanPrompt(callback.body)
    }

    func load() async {
        let rows = await ChatStore.shared.scheduledFireMessages(jobId: callback.jobId)
        persisted = rows.map { r in
            let cb = AgentCallback.parse(r.text)
            return .init(index: cb?.fireIndex, at: r.createdAt, sessionId: r.sessionId,
                         coalesced: ScheduledTaskDetailModel.coalescedCount(in: r.text))
        }
        rebuildHistory()
        historyLoaded = true
        var titles: [String: String] = [:]
        for sid in Set(history.compactMap { $0.isOtherSession ? $0.sessionId : nil }) {
            if let s = await ChatStore.shared.getSession(sid) {
                titles[sid] = s.title ?? ""
            }
        }
        otherSessionTitles = titles
    }

    /// Re-merge with the live fire log (called on appear and on each tick, so
    /// a run that lands while the page is open shows up).
    func rebuildHistory() {
        let memory = (job?.fireLog ?? []).map {
            ScheduledTaskDetailModel.MemoryFire(index: $0.index, at: $0.at, sessionId: $0.sessionId, ok: $0.ok)
        }
        let running = isProcessingNow ? job?.firedCount : nil
        let rows = ScheduledTaskDetailModel.mergeHistory(persisted: persisted, memory: memory,
                                                         currentIndex: callback.fireIndex,
                                                         hostSessionId: hostSessionId,
                                                         runningIndex: running)
        if rows != history { history = rows }
    }
}
