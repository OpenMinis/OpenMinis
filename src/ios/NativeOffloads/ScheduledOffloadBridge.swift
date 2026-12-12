//
//  ScheduledOffloadBridge.swift
//  MinisApp
//
//  Swift bridge for the `minis-scheduled` offload (T-p2-minis-scheduled).
//  Parses the CLI's argument bag into an AgentJob, arms it via
//  ScheduledJobRunner, and answers with the same JSON shapes Android's
//  ScheduledTaskOffloadHandler emits so a Skill written on one platform
//  reads the same fields on the other.
//

import Foundation

private let logger = AppLogger(category: "ScheduledOffload")

@objc public class ScheduledOffloadBridge: NSObject {

    /// Blocking helper: the offload handler runs on the iSH guest thread,
    /// never on main, so a semaphore around a main-actor Task is safe here.
    private static func onMain<T>(_ body: @escaping @MainActor () async -> T) -> T {
        let sem = DispatchSemaphore(value: 0)
        var out: T!
        Task { @MainActor in
            out = await body()
            sem.signal()
        }
        sem.wait()
        return out
    }

    // MARK: - create

    /// `args` carries the raw CLI strings (nil when absent). Returns either
    /// `{created: <job>}` or `{ok:false, error, message}`.
    @objc public static func create(args: NSDictionary) -> NSDictionary {
        func str(_ k: String) -> String? {
            guard let v = args[k] as? String, !v.isEmpty else { return nil }
            return v
        }
        let prompt = str("prompt") ?? ""
        let label = str("label")
        let modelArg = str("model")
        // [T-scheduled-thinking-level] Validated here rather than silently
        // coerced: a typo like `--thinking hgih` must not quietly run the job
        // at `off` for the rest of its schedule.
        var thinkingLevel: ThinkingLevel? = nil
        if let raw = str("thinking") {
            let parsed = ThinkingLevel.decoded(raw)
            guard parsed.rawValue.caseInsensitiveCompare(raw) == .orderedSame else {
                return error("--thinking must be one of: off, low, medium, high, xhigh")
            }
            thinkingLevel = parsed
        }
        let disabled = (args["disabled"] as? Bool) ?? false

        // ── Target ───────────────────────────────────────────────────────
        // [T-offload-caller-session] The chat that RAN the command, from the
        // calling task's fs_context. mountedSessionIdSnapshot is only the chat
        // that started a shell command last; with several chats running at
        // once a default (follow-up) job could be filed under — and fire into
        // — another chat. Same root cause as the browser crosstalk fix
        // (T-browser-pool-caller-session, 9d5f9f7e8).
        let callerFsContext = (args["caller_fs_context"] as? NSNumber)?.uint64Value ?? 0
        let caller = ISHExecutionCoordinator.callerSessionId(fsContext: callerFsContext)
        let callerSid = caller.sid
        logger.info("[ScheduledOffload] create caller=\(callerSid?.prefix(8) ?? "nil") via=\(caller.source)")
        // [T-scheduled-default-follow-up] Omitted --target means "this chat"
        // when a chat ran the command, and a new chat only when none did.
        let (targetRaw, targetDefaulted) = ScheduledTargetDelivery.resolveTarget(
            explicit: str("target"), session: str("session"), callerSession: callerSid)
        let target: AgentJobTarget
        switch targetRaw {
        case "new":
            target = .new
        case "follow-up", "followup", "append":
            guard let sid = str("session") ?? callerSid else {
                return error("--session required for follow-up target (or run from inside a session)")
            }
            target = .followUp(sessionId: sid)
        case "rerun":
            guard let sid = str("session") ?? callerSid else { return error("--session required for rerun target") }
            guard let mid = str("message") else { return error("--message required for rerun target") }
            target = .rerun(sessionId: sid, messageId: mid)
        case "child-of-current", "child":
            // [T-agents-debug-only] A child-of-current job IS a helper agent
            // (ScheduledJobRunner spawns a hidden child session with
            // HelperConfig) — it obeys the same switch as delegate_task.
            guard AgentToolSwitch.agents.isEnabled else {
                return error("child-of-current is unavailable: Sub Agents are turned off in Settings › Sub Agents. Use --target new or follow-up.")
            }
            guard let sid = str("session") ?? callerSid else {
                return error("child-of-current needs a current session: run this from a chat, or pass --session")
            }
            target = .childOfCurrent(parentSessionId: sid, parentToolUseId: nil)
        default:
            return error("--target must be new|follow-up|rerun|child-of-current")
        }
        // [FIX-261107-09] Spaces and line breaks alone count as no prompt, as
        // on Android (isBlank) and Windows: a fire of one would carry no task.
        if case .rerun = target {} else if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return error("--prompt required (except for rerun target)")
        }

        // ── Model [OpenMinis#445] ────────────────────────────────────────
        // Resolved and checked now: the raw flag used to be stored as the
        // entry id, so `entry:<id>` or a bare model id matched nothing and
        // every fire quietly ran on the default model.
        var modelEntryId: String? = nil
        if let raw = modelArg {
            guard case .new = target else {
                return error("--model only applies to --target new; a follow-up, rerun or child-of-current fire runs in an existing chat and keeps that chat's model")
            }
            switch resolveModelArg(raw) {
            case .success(let id): modelEntryId = id
            case .failure(let f): return error("--model: \(f.message)")
            }
        }

        // ── Preset first step [T-scheduled-preset-tool] ──────────────────
        var timeoutSeconds: Double? = nil
        if let raw = str("command_timeout") {
            guard let secs = ScheduledJobRunner.parseDuration(raw) else {
                return error("--command-timeout must be a duration like 90s, 2m, 1h")
            }
            timeoutSeconds = secs
        }
        let presetToolCall: ScheduledPresetToolCall?
        switch ScheduledPresetToolCall.fromCLI(command: str("command"), timeoutSeconds: timeoutSeconds,
                                               tool: str("tool"), toolArgs: str("tool_args")) {
        case .success(let preset): presetToolCall = preset
        case .failure(let e): return error(e.message)
        }
        // A rerun replays an existing user message; there is no fresh turn
        // whose first step the preset could be.
        if presetToolCall != nil, case .rerun = target {
            return error("--command/--tool cannot be used with --target rerun (it replays an existing message)")
        }

        // ── Trigger (explicit --trigger, else inferred from the given args) ──
        let triggerRaw = str("trigger")?.lowercased()
            ?? (str("after") != nil ? "once"
                : str("interval") != nil ? "loop"
                : str("time") != nil ? "cron"
                : str("of") != nil ? "on-completion"
                : nil)
        guard let triggerKind = triggerRaw else {
            return error("Give a trigger: --after <dur> (once), --interval <dur> [--count N] (loop), --time HH:MM [--repeat …] (cron), or --trigger on-completion --of <jobId>")
        }
        let trigger: AgentJobTrigger
        var count: Int? = nil
        switch triggerKind {
        case "once":
            if let after = str("after") {
                guard let secs = ScheduledJobRunner.parseDuration(after), secs >= 1 else { return error("--after must be a duration like 30m, 2h, 90s") }
                trigger = .once(after: secs)
            } else if let time = str("time") {
                guard let (h, m) = parseTime(time) else { return error("--time must be HH:MM") }
                guard let next = ScheduledJobRunner.nextCronDate(hour: h, minute: m, days: [], start: nil, end: nil, from: Date()) else {
                    return error("no future occurrence of --time \(time)")
                }
                trigger = .once(after: next.timeIntervalSinceNow)
            } else {
                return error("once needs --after <duration> or --time HH:MM")
            }
        case "loop":
            guard let iv = str("interval"), let secs = ScheduledJobRunner.parseDuration(iv), secs >= 60 else {
                return error("--interval must be a duration of at least 60s (e.g. 10m)")
            }
            if let c = str("count") {
                guard let n = Int(c), n >= 1 else { return error("--count must be a positive integer") }
                count = n
            }
            trigger = .loop(interval: secs, count: count)
        case "cron":
            guard let time = str("time"), let (h, m) = parseTime(time) else { return error("--time HH:MM required for cron") }
            let repeatRaw = (str("repeat") ?? "daily").lowercased()
            let days: Set<Int>
            switch repeatRaw {
            case "once":
                guard let next = ScheduledJobRunner.nextCronDate(hour: h, minute: m, days: [], start: nil, end: nil, from: Date()) else {
                    return error("no future occurrence of --time \(time)")
                }
                trigger = .once(after: next.timeIntervalSinceNow)
                return finishCreate(prompt: prompt, label: label, trigger: trigger, target: target,
                                    modelEntryId: modelEntryId, thinkingLevel: thinkingLevel,
                                    presetToolCall: presetToolCall,
                                    targetDefaulted: targetDefaulted,
                                    creatorSessionId: callerSid, disabled: disabled)
            case "daily": days = Set(1...7)
            case "weekdays": days = Set(2...6)
            case "custom":
                guard let d = str("days"), let parsed = parseDays(d), !parsed.isEmpty else {
                    return error("--days required for custom repeat (e.g. mon,tue,fri)")
                }
                days = parsed
            default:
                return error("--repeat must be once|daily|weekdays|custom")
            }
            trigger = .cron(hour: h, minute: m, days: days,
                            start: str("start").flatMap(parseDate), end: str("end").flatMap(parseDate))
        case "on-completion", "oncompletion", "on_completion":
            guard let of = str("of") else { return error("--of <jobId> required for on-completion trigger") }
            trigger = .onCompletion(ofJobId: of)
        default:
            return error("--trigger must be once|loop|cron|on-completion")
        }
        return finishCreate(prompt: prompt, label: label, trigger: trigger, target: target,
                            modelEntryId: modelEntryId, thinkingLevel: thinkingLevel,
                                    presetToolCall: presetToolCall,
                                    targetDefaulted: targetDefaulted,
                                    creatorSessionId: callerSid, disabled: disabled)
    }

    private static func finishCreate(prompt: String, label: String?, trigger: AgentJobTrigger,
                                     target: AgentJobTarget, modelEntryId: String?, thinkingLevel: ThinkingLevel?,
                                     presetToolCall: ScheduledPresetToolCall?,
                                     targetDefaulted: Bool,
                                     creatorSessionId: String?, disabled: Bool) -> NSDictionary {
        onMain {
            let registry = AgentJobRegistry.shared
            // [T-scheduled-default-follow-up] Resolve where the fires land NOW,
            // so a bad session id fails at create time instead of on every fire,
            // and so the answer can say it plainly.
            var target = target
            if case .followUp(let sid) = target, await ChatStore.shared.getSession(sid) == nil {
                guard targetDefaulted else {
                    return error("--session \(sid) does not exist; follow-up needs an existing chat")
                }
                // Defaulted onto a chat that is gone (a stale caller snapshot):
                // fall back to what an omitted --target used to mean.
                logger.warning("[minis-scheduled] defaulted follow-up session \(sid.prefix(8)) not found — using new")
                target = .new
            }
            let destination = await Self.destination(for: target, callerSid: creatorSessionId,
                                                      label: label)
            let job = registry.register(title: label ?? String(prompt.prefix(40)), label: label,
                                        origin: .cli, trigger: trigger, target: target, prompt: prompt)
            job.modelEntryId = modelEntryId
            job.thinkingLevel = thinkingLevel
            job.presetToolCall = presetToolCall
            // [T-scheduled-session-ownership] The conversation that ran the CLI.
            job.creatorSessionId = creatorSessionId
            job.isEnabled = !disabled
            ScheduledJobRunner.arm(job)
            logger.info("[minis-scheduled] created \(job.logLabel)")
            let delivery = ScheduledTargetDelivery.sentence(destination, defaulted: targetDefaulted)
            logger.info("[minis-scheduled] \(job.id.prefix(8)) \(delivery)")
            return ["created": registry.jobDict(job),
                    "delivery": delivery,
                    "deliveryTarget": ScheduledTargetDelivery.summary(destination, defaulted: targetDefaulted),
                    "note": "The task is saved: if Minis is killed it is restored at the next launch, and a run missed meanwhile runs once then (a calendar time missed by more than 30 minutes is skipped). Nothing runs while the app is not running; a reminder notification is registered as insurance. For guaranteed execution at an exact time with the app closed, use an Apple Shortcuts automation."] as NSDictionary
        }
    }

    /// Where `target`'s fires land, with session titles for the sentence.
    @MainActor
    private static func destination(for target: AgentJobTarget, callerSid: String?,
                                     label: String?) async -> ScheduledTargetDelivery.Destination {
        switch target {
        case .new:
            return .newChat(label: label)
        case .followUp(let sid):
            let title = await ChatStore.shared.getSession(sid)?.title
            return .followUp(sessionId: sid, title: title, isCallerSession: sid == callerSid)
        case .rerun(let sid, let mid):
            let title = await ChatStore.shared.getSession(sid)?.title
            return .rerun(sessionId: sid, messageId: mid, title: title)
        case .childOfCurrent(let parent, _):
            return .childOfCurrent(parentSessionId: parent, isCallerSession: parent == callerSid)
        }
    }

    // MARK: - list / delete / enable / run

    @objc public static func list() -> NSDictionary {
        onMain {
            let registry = AgentJobRegistry.shared
            let jobs = registry.list().map { registry.jobDict($0) }
            return ["tasks": jobs, "count": jobs.count] as NSDictionary
        }
    }

    @objc public static func delete(id: String) -> NSDictionary {
        onMain {
            let registry = AgentJobRegistry.shared
            guard let job = registry.job(id: id) ?? registry.job(label: id) else {
                return ["ok": false, "error": "not_found", "message": "no task with id=\(id)"] as NSDictionary
            }
            registry.cancel(jobId: job.id, reason: "cli delete")
            registry.remove(jobId: job.id)
            return ["deleted": job.id] as NSDictionary
        }
    }

    @objc public static func setEnabled(id: String, enabled: Bool) -> NSDictionary {
        onMain {
            let registry = AgentJobRegistry.shared
            guard let job = registry.job(id: id) ?? registry.job(label: id) else {
                return ["ok": false, "error": "not_found", "message": "no task with id=\(id)"] as NSDictionary
            }
            registry.setEnabled(jobId: job.id, enabled: enabled)
            return ["id": job.id, "enabled": enabled] as NSDictionary
        }
    }

    @objc public static func run(id: String) -> NSDictionary {
        onMain {
            let registry = AgentJobRegistry.shared
            guard let job = registry.job(id: id) ?? registry.job(label: id) else {
                return ["ok": false, "error": "not_found", "message": "no task with id=\(id)"] as NSDictionary
            }
            let outcome = await ScheduledJobRunner.fireNow(job)
            var out: [String: Any] = ["id": job.id, "ran": outcome["fired"] ?? false]
            if let sid = outcome["session_id"] as? String { out["sessionId"] = sid }
            if outcome["deferred"] as? Bool == true {
                // [T-limits-per-parent] Child-of-current with the parent's sub agent slots full.
                out["deferred"] = true
                out["note"] = "The parent conversation already has \(AgentJobRegistry.maxChildJobsPerParent) sub agents running, so this run waits and starts by itself as soon as one finishes. Do not run it again."
            } else {
                out["note"] = "Returned as soon as the prompt was handed to the session; poll `minis-sessions-cli status --id <sessionId>` for completion."
            }
            return out as NSDictionary
        }
    }

    // MARK: - parsing

    /// `--model` to an entry id. A job carries one entry id only (no group
    /// field in its synced/backed-up record), so `group:` is refused here
    /// rather than silently dropped; Android binds groups.
    private static func resolveModelArg(_ raw: String) -> Result<String, ModelSourceRef.Failure> {
        onMain {
            let store = ProviderConfigStore.shared
            let entries = store.config.modelEntries.map {
                ModelSourceRef.Entry(id: $0.id, modelId: $0.baseModel.id,
                                     visible: !$0.isHidden && (store.instance(for: $0.providerInstanceId)?.isEnabled ?? false))
            }
            switch ModelSourceRef.resolve(raw, entries: entries, groupIds: store.config.modelGroups.map(\.id),
                                          normalize: { store.normalizeEntryRef($0) }, allowBare: true) {
            case .success(.entry(let id)): return .success(id)
            case .success(.group): return .failure(ModelSourceRef.Failure(message:
                "group:<id> is not supported for scheduled tasks on iOS yet; pass entry:<id> (see `minis-config get models`)"))
            case .failure(let f): return .failure(f)
            }
        }
    }

    private static func error(_ message: String) -> NSDictionary {
        ["ok": false, "error": "invalid_args", "message": message]
    }

    private static func parseTime(_ s: String) -> (Int, Int)? {
        let parts = s.split(separator: ":")
        guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]),
              (0...23).contains(h), (0...59).contains(m) else { return nil }
        return (h, m)
    }

    private static func parseDays(_ s: String) -> Set<Int>? {
        let map: [String: Int] = ["sun": 1, "mon": 2, "tue": 3, "wed": 4, "thu": 5, "fri": 6, "sat": 7]
        var out = Set<Int>()
        for raw in s.lowercased().split(separator: ",") {
            let key = String(raw.trimmingCharacters(in: .whitespaces).prefix(3))
            guard let d = map[key] else { return nil }
            out.insert(d)
        }
        return out
    }

    private static func parseDate(_ s: String) -> Date? {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.date(from: s)
    }
}
