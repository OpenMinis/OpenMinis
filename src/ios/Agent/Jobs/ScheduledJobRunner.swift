import Foundation
import UserNotifications

private let logger = AppLogger(category: "ScheduledJobRunner")

// [T-p2-minis-scheduled] The execution half of component B: arms a job's
// trigger (once / loop / cron / on-completion / immediate) as an in-process
// Task and, when it fires, lands the job's prompt on its target through
// component A (`submitProgrammaticPrompt`).
//
// iOS has no AlarmManager, so a timer only runs while the app process is
// alive (design v4 §8.3 / §12). [T-sched-persist] The jobs themselves are
// written to disk (ScheduledJobStore) and re-armed at the next launch, which
// also catches up a run missed while the app was not running. The insurance
// notification (§3 of the schedule design) still covers the time the app is
// not running, and it is honest about that — it never claims a result.

@MainActor
enum ScheduledJobRunner {

    static let sourceTag = "scheduled"

    // MARK: - Arm

    /// Arm (or re-arm) the job's trigger. Cancels any previous timer task.
    /// `firstFireAt` replaces the first fire of a loop / cron job — only
    /// `skipNext` passes it, to re-arm past the run being skipped.
    /// `runNowSlot` ([T-sched-run-now]) is set only by `runNow`, which has
    /// already claimed the fire: the pending run planned for that slot fires
    /// at once through this same timer loop, and the schedule then continues
    /// exactly as after a timer fire.
    static func arm(_ job: AgentJob, firstFireAt: Date? = nil, runNowSlot: Date? = nil) {
        let preclaimed = runNowSlot != nil
        job.task?.cancel()
        job.task = nil
        guard job.isEnabled, job.state == .pending else {
            logger.info("[Sched] not arming \(job.logLabel) enabled=\(job.isEnabled)")
            if preclaimed { job.fireInFlight = false }
            return
        }
        switch job.trigger {
        case .immediate:
            job.nextFireAt = Date()
            job.task = Task { @MainActor in await fire(job) ; finishIfExhausted(job) }

        case .once(let after):
            // [T-sched-persist] `firstFireAt` re-arms a restored job at its
            // original time (or a catch-up) instead of `after` from now.
            let at = preclaimed ? Date() : (firstFireAt ?? Date().addingTimeInterval(after))
            job.nextFireAt = at
            scheduleInsurance(job, at: at)
            job.task = Task { @MainActor in
                guard await sleepUntil(at) else {
                    if preclaimed { job.fireInFlight = false }
                    return
                }
                await fire(job, claimed: preclaimed)
                AgentJobRegistry.shared.finish(job.id, state: .done, result: nil, keepIfChildRunning: true)
            }

        case .loop(let interval, _):
            let first = preclaimed ? Date() : (firstFireAt ?? Date().addingTimeInterval(interval))
            job.nextFireAt = first
            scheduleInsurance(job, at: first)
            job.task = Task { @MainActor in
                var next = first
                var claimed = preclaimed
                while !Task.isCancelled {
                    guard await sleepUntil(next) else {
                        if claimed { job.fireInFlight = false }
                        return
                    }
                    await fire(job, claimed: claimed)
                    claimed = false
                    // Re-armed while firing (skipNext): the new task owns the schedule.
                    if Task.isCancelled { return }
                    if let r = job.remaining, r <= 0 {
                        AgentJobRegistry.shared.finish(job.id, state: .done, result: nil, keepIfChildRunning: true)
                        return
                    }
                    next = Date().addingTimeInterval(interval)
                    job.nextFireAt = next
                    scheduleInsurance(job, at: next)
                }
            }

        case .cron(let hour, let minute, let days, let start, let end):
            guard let first = preclaimed ? Date() : (firstFireAt
                    ?? nextCronDate(hour: hour, minute: minute, days: days, start: start, end: end, from: Date())) else {
                logger.info("[Sched] cron has no future fire (window ended) — finishing \(job.id.prefix(8))")
                AgentJobRegistry.shared.finish(job.id, state: .done, result: nil)
                return
            }
            job.nextFireAt = first
            scheduleInsurance(job, at: first)
            job.task = Task { @MainActor in
                var next = first
                // The slot this fire consumes: the fire time itself, except
                // for "Run now", which fires a later slot early.
                var slot = runNowSlot ?? first
                var claimed = preclaimed
                while !Task.isCancelled {
                    guard await sleepUntil(next) else {
                        if claimed { job.fireInFlight = false }
                        return
                    }
                    job.firingSlot = slot
                    await fire(job, claimed: claimed)
                    claimed = false
                    if Task.isCancelled { return }
                    guard let n = nextCronDate(hour: hour, minute: minute, days: days, start: start, end: end,
                                               from: ScheduledFireClaim.cronSearchStart(now: Date(), consumedSlot: slot)) else {
                        AgentJobRegistry.shared.finish(job.id, state: .done, result: nil, keepIfChildRunning: true)
                        return
                    }
                    next = n
                    slot = n
                    job.nextFireAt = n
                    scheduleInsurance(job, at: n)
                }
            }

        case .onCompletion(let ofJobId):
            job.nextFireAt = nil
            job.task = Task { @MainActor in
                let seq = NotificationCenter.default.notifications(named: .agentJobDidFinish)
                for await note in seq {
                    if Task.isCancelled { return }
                    if (note.object as? String) == ofJobId { break }
                }
                await fire(job, upstreamJobId: ofJobId)
                AgentJobRegistry.shared.finish(job.id, state: .done, result: nil, keepIfChildRunning: true)
            }
        }
        logger.info("[Sched] ARMED \(job.logLabel) next=\(job.nextFireAt.map { Self.iso($0) } ?? "event")")
        // [T-scheduled-active-session] The creator session is set just before
        // arming, so this is the first point the job can count as keeping its
        // conversation active.
        AgentJobRegistry.shared.jobsDidChange()
    }

    /// [T-sched-pill-menu] "Skip next run" from the chat's timer pill: drop
    /// the job's next fire and re-arm at the one after it. A loop counts the
    /// skipped run against `--count` (the schedule still ends when planned);
    /// a job with no later run — once, on-completion, the last of a loop, a
    /// cron whose window closes — is cancelled, exactly as Stop cancels it.
    static func skipNext(_ job: AgentJob) {
        // `.pending` is where a follow-up loop / cron sits between fires (and
        // while one runs); `arm` refuses anything else.
        guard job.isEnabled, job.state == .pending else { return }
        let following: (Date) -> Date? = switch job.trigger {
        case .loop(let interval, _):
            { $0.addingTimeInterval(interval) }
        case .cron(let hour, let minute, let days, let start, let end):
            { nextCronDate(hour: hour, minute: minute, days: days, start: start, end: end,
                           from: $0.addingTimeInterval(60)) }
        case .once, .onCompletion, .immediate:
            { _ in nil }
        }
        switch ScheduledBannerModel.skipPlan(next: job.nextFireAt, remaining: job.remaining, following: following) {
        case .cancel:
            logger.info("[Sched] SKIP \(job.logLabel): no later run — cancelling")
            AgentJobRegistry.shared.cancel(jobId: job.id, reason: "user skipped its last run")
        case .rearm(let at, let remaining):
            logger.info("[Sched] SKIP \(job.logLabel): next run \(iso(at)) remaining=\(remaining.map(String.init) ?? "-")")
            job.remaining = remaining
            job.skippedCount += 1
            arm(job, firstFireAt: at)
        }
    }

    // MARK: - Run now  [T-sched-run-now]

    /// The single pending -> firing transition. The armed timer (at the top of
    /// `fire`) and "Run now" both take it; the whole runner is main-actor, so
    /// this check-and-set cannot interleave with another one.
    static func claimFire(_ job: AgentJob) -> Bool {
        ScheduledFireClaim.claim(&job.fireInFlight)
    }

    /// The facts "Run now" is decided on, read live from the job.
    static func runNowFacts(_ job: AgentJob) -> ScheduledFireClaim.Facts {
        let kind: ScheduledFireClaim.Kind = switch job.trigger {
        case .once: .once
        case .loop: .loop
        case .cron: .cron
        case .onCompletion: .onCompletion
        case .immediate: .immediate
        }
        return ScheduledFireClaim.Facts(
            isEnabled: job.isEnabled,
            isPending: job.state == .pending,
            fireInFlight: job.fireInFlight,
            isRunningOrQueued: ScheduledTaskDetailStore.isProcessingNow(job) || isQueuedNow(job),
            hasTimedNextFire: job.nextFireAt != nil,
            kind: kind)
    }

    /// Whether the pill may offer "Run now" for `job` at this moment.
    static func canRunNow(_ job: AgentJob) -> Bool {
        ScheduledFireClaim.canRunNow(runNowFacts(job))
    }

    /// "Run now" from the chat's timer pill: fire the run the pill is counting
    /// down to, immediately, through the armed timer's own loop (no separate
    /// execution path). The decision is re-made here from the live job, not
    /// from what the menu showed, and the claim is taken before anything else:
    /// a timer that fires in the meantime, a second tap, or a run that started
    /// while the menu was open all make this a silent no-op.
    /// `expectedRun` is the run the menu was showing (`runsDone` when it
    /// opened): if that run has since fired or been skipped, the tap is for a
    /// run that no longer waits, and it does nothing rather than firing the
    /// one after it.
    /// Returns whether the run was started.
    @discardableResult
    static func runNow(_ job: AgentJob, expectedRun: Int? = nil) -> Bool {
        guard ScheduledFireClaim.isSameRun(expected: expectedRun, current: runsDone(job)),
              canRunNow(job), let slot = job.nextFireAt, claimFire(job) else {
            logger.info("[Sched] RUN NOW \(job.logLabel) refused — run already started, queued, or nothing to run")
            return false
        }
        logger.info("[Sched] RUN NOW \(job.logLabel) slot=\(iso(slot))")
        arm(job, runNowSlot: slot)
        return true
    }

    /// Runs already fired or skipped - the pill's `runsDone`, which names the
    /// run it counts down to.
    static func runsDone(_ job: AgentJob) -> Int { job.firedCount + job.skippedCount }

    /// A fire of `job` waiting in its session's prompt queue (the session was
    /// busy when it fired): it has started as far as the user is concerned.
    static func isQueuedNow(_ job: AgentJob) -> Bool {
        var sessions: [String] = []
        if case .followUp(let sid) = job.target { sessions.append(sid) }
        if let sid = job.runSessionId { sessions.append(sid) }
        return sessions.contains { sid in
            ViewModelCache.shared.get(for: sid)?.promptQueue.contains { queued in
                AgentCallback.parse(queued.text).map { $0.kind == .scheduled && $0.jobId == job.id } ?? false
            } ?? false
        }
    }

    /// `run --id`: fire regardless of the trigger, off-schedule. The armed
    /// timer (if any) keeps its own cadence. [T-sched-run-now] It takes the
    /// same claim, so it reports `fired: false` while another fire of the job
    /// is still in progress instead of firing it twice at once.
    static func fireNow(_ job: AgentJob) async -> [String: Any] {
        // [T-limits-per-parent] A child-of-current job whose parent has no free
        // sub agent slot would hold the CLI call until one frees, possibly for
        // minutes. Fire it in the background instead; it starts as soon as the
        // parent has a slot (`waitForChildSlot`).
        if case .childOfCurrent(let parent, _) = job.target,
           !AgentJobRegistry.shared.canStartChildJob(parent: parent) {
            Task { @MainActor in await fire(job) }
            return ["fired": false, "deferred": true, "session_id": NSNull()]
        }
        let sid = await fire(job)
        return ["fired": sid != nil, "session_id": sid ?? NSNull()]
    }

    /// [T-limits-per-parent] Poll interval while a scheduled child waits for a
    /// sub agent slot of its parent.
    static let childSlotPollSeconds: UInt64 = 2

    /// [T-limits-per-parent] Wait until `parent` has a free sub agent slot.
    ///
    /// A scheduled child-of-current run is a sub agent of `parent` and counts
    /// against the same per-parent allowance as a delegation. It used to start
    /// without checking, so a timer could push a parent past its cap and make
    /// every delegation of that conversation queue behind it. Now it waits.
    /// False when the wait was abandoned: the job's task was cancelled, or the
    /// job was stopped / finished meanwhile.
    private static func waitForChildSlot(parent: String, job: AgentJob) async -> Bool {
        let registry = AgentJobRegistry.shared
        var waited = false
        while !registry.canStartChildJob(parent: parent) {
            if !waited {
                logger.info("[Sched] FIRE \(job.logLabel) deferred — parent \(parent.prefix(8)) has \(AgentJobRegistry.maxChildJobsPerParent) sub agents running")
                waited = true
            }
            do { try await Task.sleep(nanoseconds: childSlotPollSeconds * 1_000_000_000) } catch { return false }
            guard !Task.isCancelled, job.state == .pending || job.state == .running else { return false }
        }
        if waited { logger.info("[Sched] FIRE \(job.logLabel) — parent \(parent.prefix(8)) has a free sub agent slot, starting") }
        return true
    }

    // MARK: - Fire

    /// Land the prompt on the target. Returns the session the prompt went to.
    ///
    /// [T-sched-run-now] Starts with the claim (`claimFire`), unless the
    /// caller already holds it (`claimed`, "Run now"); a fire whose claim is
    /// refused does nothing - another fire of this job is in progress. The
    /// claim is released when this returns.
    @discardableResult
    private static func fire(_ job: AgentJob, upstreamJobId: String? = nil, claimed: Bool = false) async -> String? {
        if !claimed {
            guard claimFire(job) else {
                logger.info("[Sched] FIRE \(job.logLabel) skipped — another fire of this job is in progress")
                return nil
            }
        }
        // [T-sched-persist] Written to disk before the prompt is handed over,
        // so a kill mid-fire is restored as "this run happened" (counted, not
        // run again) rather than as a missed run that would fire twice.
        ScheduledJobStore.shared.fireStarted(job)
        defer { job.fireInFlight = false }
        defer { ScheduledJobStore.shared.fireEnded(job) }
        let registry = AgentJobRegistry.shared
        var prompt = job.prompt ?? ""
        if let up = upstreamJobId, let upstream = registry.job(id: up) {
            prompt = prompt.replacingOccurrences(of: "{{result}}", with: upstream.resultText ?? "")
        }
        // [T-scheduled-task-card] Wrap the injected turn in the callback
        // envelope so the UI renders it as a card instead of a right-aligned
        // user bubble — it is the scheduler firing, not something the user
        // typed. `scheduledEnvelope` keeps `roundPrefix`'s line inside the
        // body verbatim, so what the MODEL reads is unchanged.
        let text = scheduledEnvelope(job, prompt: prompt)
        cancelInsurance(job)

        switch job.target {
        case .new:
            guard let entry = resolveModel(for: job) else {
                logger.warning("[Sched] fire \(job.id.prefix(8)): no model to run on")
                registry.recordFire(job.id, sessionId: nil, ok: false)
                return nil
            }
            let session = await ChatStore.shared.createSession(modelId: entry.model.id,
                                                               title: job.label.map { "Scheduled · \($0)" },
                                                               source: sourceTag)
            if let pinned = pinnedEntry(for: job) {
                ProviderConfigStore.shared.setBinding(
                    SessionModelBinding(sessionId: session.id, primarySource: .directEntry(modelEntryId: pinned.id)),
                    for: session.id)
            }
            applyThinkingLevel(job, sessionId: session.id, entry: entry)
            let (vm, _) = ViewModelCache.shared.getOrCreate(for: session.id)
            await vm.loadSession()
            vm.sessionSource = sourceTag
            let outcome = vm.submitProgrammaticPrompt(text, origin: .job(jobId: job.id), silent: true,
                                                     presetToolCall: presetFor(job))
            logger.info("[Sched] FIRE \(job.logLabel) → new session \(session.id.prefix(8)) outcome=\(String(describing: outcome))")
            if case .rejected = outcome { registry.recordFire(job.id, sessionId: session.id, ok: false) }
            else { registry.recordFire(job.id, sessionId: session.id, ok: true) }
            return session.id

        case .followUp(let sid):
            guard await ChatStore.shared.getSession(sid) != nil else {
                logger.warning("[Sched] fire \(job.id.prefix(8)): follow-up session \(sid.prefix(8)) is gone — abort")
                registry.recordFire(job.id, sessionId: nil, ok: false)
                return nil
            }
            let (vm, fresh) = ViewModelCache.shared.getOrCreate(for: sid)
            if fresh || vm.messages.isEmpty { await vm.loadSession() }
            applyThinkingLevel(job, sessionId: sid, entry: vm.resolveCurrentEntry())
            let outcome = vm.submitProgrammaticPrompt(text, origin: .job(jobId: job.id), silent: true,
                                                     presetToolCall: presetFor(job))
            logger.info("[Sched] FIRE \(job.logLabel) → follow-up \(sid.prefix(8)) outcome=\(String(describing: outcome))")
            if case .rejected = outcome { registry.recordFire(job.id, sessionId: sid, ok: false) }
            else { registry.recordFire(job.id, sessionId: sid, ok: true) }
            return sid

        case .rerun(let sid, let messageId):
            // The sessions bridge blocks its caller with a semaphore and
            // hops to the main actor inside — never call it from here directly.
            let ok: Bool = await Task.detached {
                let dict = SessionsOffloadBridge.retryMessage(sessionId: sid, messageId: messageId, attachmentPaths: [])
                return (dict["ok"] as? Bool) ?? false
            }.value
            logger.info("[Sched] FIRE \(job.logLabel) → rerun \(sid.prefix(8))/\(messageId.prefix(8)) ok=\(ok)")
            registry.recordFire(job.id, sessionId: sid, ok: ok)
            return ok ? sid : nil

        case .childOfCurrent(let parentSid, _):
            // [T-agents-debug-only] Defence in depth behind the CLI check:
            // a job armed while Agents was on must not spawn a helper after
            // the switch went off (or in a Release build, where it is
            // always off). Recorded as a failed fire; no child is created.
            guard AgentToolSwitch.agents.isEnabled else {
                logger.warning("[Sched] fire \(job.id.prefix(8)): child-of-current refused — Sub Agents are off (Settings › Sub Agents)")
                registry.recordFire(job.id, sessionId: nil, ok: false)
                return nil
            }
            // [T-limits-per-parent] Same per-parent cap as a delegation: wait for
            // a free slot, then hold it (reservation) across the awaits below
            // until the job is running.
            guard await waitForChildSlot(parent: parentSid, job: job) else {
                logger.info("[Sched] fire \(job.id.prefix(8)): abandoned while waiting for a sub agent slot")
                return nil
            }
            let slotReservation = "sched:\(job.id)"
            registry.reserveChildStart(key: slotReservation, parent: parentSid)
            defer { registry.releaseChildStart(key: slotReservation) }
            let (parentVM, parentFresh) = ViewModelCache.shared.getOrCreate(for: parentSid)
            if parentFresh { await parentVM.loadSession() }
            guard let resolution = SubAgentModelResolver.resolve(subAgent: nil, parent: parentVM) else {
                logger.warning("[Sched] fire \(job.id.prefix(8)): parent has no model")
                registry.recordFire(job.id, sessionId: nil, ok: false)
                return nil
            }
            let title = job.label ?? job.title
            let session = await ChatStore.shared.createSession(modelId: resolution.entry.model.id,
                                                               title: AgentJobRegistry.childSessionTitle(title),
                                                               source: sourceTag,
                                                               parentSessionId: parentSid,
                                                               parentToolUseId: nil)
            ProviderConfigStore.shared.setBinding(
                SessionModelBinding(sessionId: session.id, primarySource: resolution.source), for: session.id)
            applyThinkingLevel(job, sessionId: session.id, entry: resolution.entry)
            // [T-limits-per-parent] Child pool, like a delegated sub agent: a
            // scheduled child used to land in the user's conversation pool.
            let (child, _) = ViewModelCache.shared.getOrCreate(for: session.id, kind: .child)
            await child.loadSession()
            child.sessionSource = sourceTag
            child.helperConfig = HelperConfig(parentSessionId: parentSid, parentToolUseId: "",
                                              jobId: job.id, maxTurns: AIChatViewModel.helperMaxTurns,
                                              title: title, modelOrigin: resolution.origin)
            child.memoryEnabled = false
            child.suppressGeneralCompletionNotification = true
            child.browserTabPool = parentVM.browserTabPool
            job.modelOrigin = resolution.origin.rawValue
            // [T-agent-model-identity] A scheduled child has no parent block;
            // the job carries its identity so the completion callback and
            // the transcript page still say what it ran on.
            job.modelIdentity = HelperModelIdentity.make(resolution: resolution)
            let outcome = child.submitProgrammaticPrompt(text, origin: .job(jobId: job.id), silent: true,
                                                     presetToolCall: presetFor(job))
            logger.info("[Sched] FIRE \(job.logLabel) → child \(session.id.prefix(8)) of \(parentSid.prefix(8)) outcome=\(String(describing: outcome))")
            guard outcome == .sent else {
                registry.recordFire(job.id, sessionId: session.id, ok: false)
                return nil
            }
            // The registry's loop-end observer closes the job and runs
            // `then: .followUpParent`; the insurance notification covers a
            // kill in between (design §8.6).
            registry.markRunning(job.id, sessionId: session.id)
            registry.releaseChildStart(key: slotReservation)   // counted as running now
            JobInsuranceNotification.schedule(
                jobId: job.id,
                at: Date().addingTimeInterval(TimeInterval(AIChatViewModel.helperMaxMinutes * 60)),
                title: AppLocalized("Minis agent"),
                body: String(format: AppLocalized("The agent \"%@\" may have finished or been interrupted. Open to check."), title),
                userInfo: ["sessionId": parentSid, "childSessionId": session.id, "helperJobId": job.id])
            return session.id
        }
    }

    /// [T-scheduled-preset-tool] The job's preset tool call, paired with the
    /// title its card shows. nil for jobs without `--command` / `--tool`.
    private static func presetFor(_ job: AgentJob) -> ScheduledPresetToolCallRequest? {
        guard let preset = job.presetToolCall else { return nil }
        return ScheduledPresetToolCallRequest(jobId: job.id, call: preset, title: job.label ?? job.title)
    }

    private static func finishIfExhausted(_ job: AgentJob) {
        if job.state == .pending {
            AgentJobRegistry.shared.finish(job.id, state: .done, result: nil, keepIfChildRunning: true)
        }
    }

    // MARK: - Pieces

    /// Structured prefix (schedule design §1.5): the model must know which
    /// fire this is, and how many remain, to decide when to wrap up.
    /// [T-scheduled-task-card] The scheduled firing wrapped as an
    /// `<agent_callback kind="scheduled">` envelope.
    ///
    /// The body is EXACTLY what used to be submitted — `roundPrefix(job) +
    /// prompt` — so the model's input is byte-identical to before this change.
    /// That is deliberate: the prompt instructs the model to decide from the
    /// remaining count whether to start wrapping up, and quietly relocating
    /// that fact into an XML attribute it may not attend to would be a
    /// behaviour change disguised as a display change. The attributes exist
    /// only so the card can show fire/remaining without re-parsing prose.
    /// [T-scheduled-banner] The job as a scheduled-task callback, so the chat
    /// banner opens the SAME task page a fired card opens
    /// (`ScheduledTaskDetailView`, via `.openAgentCallback`) — for a job that
    /// may not have fired yet and so has no card. The page reads the live job
    /// by id; these fields are only its fallback.
    static func detailCallback(for job: AgentJob) -> AgentCallback {
        AgentCallback(kind: .scheduled, jobId: job.id, childSessionId: nil,
                      title: job.label ?? job.title, status: "running",
                      tier: nil, elapsed: nil, tool: nil, activity: nil, turn: nil,
                      summary: nil, body: job.prompt ?? "",
                      fireIndex: job.firedCount, remaining: job.remaining,
                      triggerLabel: job.trigger.logLabel,
                      nextFireAt: job.nextFireAt.map { iso($0) })
    }

    static func scheduledEnvelope(_ job: AgentJob, prompt: String) -> String {
        var fireIndex: Int?
        var remaining: Int?
        switch job.trigger {
        case .loop, .cron:
            fireIndex = job.firedCount + 1
            remaining = job.remaining.map { max(0, $0 - 1) }
        default:
            break
        }
        // [T-scheduled-next-fire] When this job will fire AGAIN, so the card can
        // say the task is still planned rather than leaving the user to assume
        // the card's appearance meant it finished.
        //
        // Computed here, not read from `job.nextFireAt`: the envelope is built
        // BEFORE `fire()` runs, so that field still holds the fire happening
        // right now. `arm`'s own scheduling maths is mirrored rather than
        // shared because arm computes the next date only AFTER the fire
        // completes, which is too late to put in this envelope.
        //
        // nil means "no more" — the card then says the task is done instead of
        // promising a fire that will never come.
        let nextFire: Date? = {
            switch job.trigger {
            case .loop(let interval, _):
                // `remaining` is decremented by recordFire during this very
                // firing, so the value here is what will be left afterwards.
                if let r = job.remaining, r - 1 <= 0 { return nil }
                return Date().addingTimeInterval(interval)
            case .cron(let h, let m, let days, let start, let end):
                return nextCronDate(hour: h, minute: m, days: days, start: start, end: end,
                                    from: ScheduledFireClaim.cronSearchStart(now: Date(),
                                                                             consumedSlot: job.firingSlot ?? Date()))
            case .once, .immediate, .onCompletion:
                return nil
            }
        }()
        let callback = AgentCallback(
            kind: .scheduled,
            jobId: job.id,
            childSessionId: nil,
            title: job.label ?? job.title,
            // Not a lifecycle state — this envelope reports one firing that is
            // happening now, and `running` is what the card's neutral styling
            // and `localizedStatus` already key off.
            status: "running",
            tier: nil, elapsed: nil, tool: nil, activity: nil, turn: nil,
            summary: nil,
            // [T-scheduled-preset-tool] The note line exists only for a job
            // with a preset, so every other job's body stays byte-identical.
            body: roundPrefix(job) + (job.presetToolCall?.envelopeNote ?? "") + prompt,
            fireIndex: fireIndex,
            remaining: remaining,
            triggerLabel: job.trigger.logLabel,
            nextFireAt: nextFire.map { iso($0) }
        )
        return callback.xml
    }

    static func roundPrefix(_ job: AgentJob) -> String {
        let name = job.label ?? job.title
        switch job.trigger {
        case .loop, .cron:
            let fire = job.firedCount + 1
            let remaining = job.remaining.map { " · remaining \($0 - 1 < 0 ? 0 : $0 - 1)" } ?? ""
            return "[Scheduled task \"\(name)\" · fire \(fire)\(remaining) · \(job.trigger.logLabel)]\n"
        case .onCompletion(let of):
            return "[Scheduled task \"\(name)\" · triggered by completion of job \(of.prefix(8))]\n"
        case .once, .immediate:
            return "[Scheduled task \"\(name)\"]\n"
        }
    }

    /// [T-scheduled-thinking-level] Apply the job's `--thinking` override to
    /// the session it is about to fire into.
    ///
    /// nil means "leave it alone", which is what every pre-existing job has:
    /// a `.followUp` keeps the conversation's own level, and a `.new` session
    /// keeps whatever its group default gave it. Only an explicit flag writes.
    ///
    /// Clamped to the entry's `effectiveMaxThinkingLevel` for the same reason
    /// the send path clamps ([T-fallback-thinking-preclamp]): asking a model
    /// for a level above its ceiling is a 400, and a scheduled job would repeat
    /// that failure on every fire with nobody watching.
    static func applyThinkingLevel(_ job: AgentJob, sessionId: String, entry: ModelEntry?) {
        guard let requested = job.thinkingLevel else { return }
        let store = ProviderConfigStore.shared
        let level = entry.map { min(requested, $0.effectiveMaxThinkingLevel) } ?? requested
        var cfg = store.inferenceConfig(for: sessionId) ?? SessionInferenceConfig()
        guard cfg.thinkingLevel != level else { return }
        cfg.thinkingLevel = level
        store.setInferenceConfig(cfg, for: sessionId)
        logger.info("[Sched] \(job.id.prefix(8)) thinking=\(level.rawValue) on \(sessionId.prefix(8))")
    }

    private static func resolveModel(for job: AgentJob) -> ModelEntry? {
        let store = ProviderConfigStore.shared
        if let e = pinnedEntry(for: job) { return e }
        if let gid = store.defaultPrimaryGroupId, let group = store.group(for: gid),
           let id = ModelGroupRouter.resolve(group: group, sessionId: job.id, store: store),
           let e = store.entry(for: id) { return e }
        return store.resolvedAgentLoopEntries.first
    }

    /// The entry a job's `--model` pins. [OpenMinis#445] A job created before
    /// create-time resolution may hold `entry:<id>` or a bare model id: those
    /// are read through the same ModelSourceRef rules (a bare model id only
    /// when one visible entry serves it). Anything else falls back as before.
    private static func pinnedEntry(for job: AgentJob) -> ModelEntry? {
        guard let override = job.modelEntryId else { return nil }
        let store = ProviderConfigStore.shared
        if let e = store.entry(for: override) { return e }
        let entries = store.config.modelEntries.map {
            ModelSourceRef.Entry(id: $0.id, modelId: $0.baseModel.id,
                                 visible: !$0.isHidden && (store.instance(for: $0.providerInstanceId)?.isEnabled ?? false))
        }
        guard case .success(.entry(let id)) = ModelSourceRef.resolve(
            override, entries: entries, groupIds: [], normalize: { store.normalizeEntryRef($0) }, allowBare: true),
            let e = store.entry(for: id) else { return nil }
        logger.info("[Sched] \(job.id.prefix(8)) legacy --model '\(override)' read as entry \(id)")
        return e
    }

    /// Sleep until `date`. Returns false when cancelled.
    /// [T-scheduled-suspend-drift] Sleep in bounded steps, re-reading the
    /// WALL CLOCK each time, instead of one `Task.sleep` for the whole delta.
    ///
    /// A single sleep is measured in process-execution time: when iOS suspends
    /// the app the countdown stops with it, so a job due in 60s that spent 10
    /// minutes backgrounded fired 10 minutes LATE on resume rather than
    /// immediately. `Date()` keeps running across suspension, so re-deriving
    /// the remaining interval every step means a wake-up finds the deadline
    /// already passed and fires at once. Same wall-clock-over-sleep-relative
    /// reasoning as the compaction watchdog (T-ios-compact-no-timeout) and
    /// BrowserTabPool.
    ///
    /// This does NOT make firing reliable while suspended — nothing can; see
    /// the header note. It only removes the drift for the common case where
    /// the process survived and simply was not scheduled for a while.
    private static let sleepStep: TimeInterval = 30

    private static func sleepUntil(_ date: Date) async -> Bool {
        while true {
            if Task.isCancelled { return false }
            let remaining = date.timeIntervalSinceNow
            if remaining <= 0 { return !Task.isCancelled }
            let chunk = min(remaining, sleepStep)
            do { try await Task.sleep(nanoseconds: UInt64(chunk * 1_000_000_000)) }
            catch { return false }
        }
    }

    /// Next occurrence of HH:MM on one of `days` (Calendar weekday numbers,
    /// 1 = Sunday), inside the optional [start, end] window.
    nonisolated static func nextCronDate(hour: Int, minute: Int, days: Set<Int>, start: Date?, end: Date?, from: Date) -> Date? {
        let cal = Calendar.current
        let allowed = days.isEmpty ? Set(1...7) : days
        let base = max(from, start ?? from)
        for offset in 0..<(7 * 53) {
            guard let day = cal.date(byAdding: .day, value: offset, to: cal.startOfDay(for: base)) else { continue }
            guard allowed.contains(cal.component(.weekday, from: day)) else { continue }
            var comps = cal.dateComponents([.year, .month, .day], from: day)
            comps.hour = hour; comps.minute = minute; comps.second = 0
            guard let candidate = cal.date(from: comps) else { continue }
            if candidate <= base { continue }
            if let end, candidate > end { return nil }
            return candidate
        }
        return nil
    }

    /// "30m" / "2h" / "90s" / "1d" / bare seconds.
    nonisolated static func parseDuration(_ s: String) -> TimeInterval? {
        let t = s.trimmingCharacters(in: .whitespaces).lowercased()
        guard !t.isEmpty else { return nil }
        let unit = t.last!
        let numPart = "0123456789.".contains(unit) ? t : String(t.dropLast())
        // [T-scheduled-duration-finite] Double() also accepts "inf", "nan" and
        // "1e20": converting such a value to Int (a timeout) traps and kills
        // the app, and an infinite interval reaches Date / notification
        // triggers. Reject non-finite input and anything past ten years.
        guard let n = Double(numPart), n.isFinite, n >= 0 else { return nil }
        let seconds: Double
        switch unit {
        case "s": seconds = n
        case "m": seconds = n * 60
        case "h": seconds = n * 3600
        case "d": seconds = n * 86400
        default:
            guard "0123456789.".contains(unit) else { return nil }
            seconds = n
        }
        guard seconds.isFinite, seconds <= maxDurationSeconds else { return nil }
        return seconds
    }

    /// Longest duration `parseDuration` accepts (ten years).
    nonisolated static let maxDurationSeconds: TimeInterval = 10 * 365 * 86400

    nonisolated static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f.string(from: d)
    }

    // MARK: - Insurance

    private static func scheduleInsurance(_ job: AgentJob, at date: Date) {
        let name = job.label ?? job.title
        JobInsuranceNotification.schedule(
            jobId: job.id, at: date.addingTimeInterval(5),
            title: AppLocalized("Minis scheduled task"),
            body: String(format: AppLocalized("\"%@\" is due. Open Minis to see whether it ran."), name),
            userInfo: job.target.parentSessionId.map { ["sessionId": $0] }
                ?? job.target.sessionIdForNavigation.map { ["sessionId": $0] } ?? [:])
    }

    private static func cancelInsurance(_ job: AgentJob) {
        JobInsuranceNotification.cancel(jobId: job.id)
    }
}

// MARK: - Insurance notification (schedule design §3)

/// A local notification registered when a job is armed and withdrawn the
/// moment the app itself handles the fire. If the process is killed first,
/// the notification is the only thing left standing — its text therefore
/// states only what is known (the task was due) and never a result.
enum JobInsuranceNotification {
    static func identifier(_ jobId: String) -> String { "job-\(jobId)" }

    static func schedule(jobId: String, at date: Date, title: String, body: String, userInfo: [String: String]) {
        guard UserDefaults.standard.object(forKey: "backgroundNotificationsEnabled") == nil
                || UserDefaults.standard.bool(forKey: "backgroundNotificationsEnabled") else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.categoryIdentifier = ShortcutNotification.categoryId
        content.userInfo = userInfo
        let interval = max(1, date.timeIntervalSinceNow)
        let request = UNNotificationRequest(identifier: identifier(jobId), content: content,
                                            trigger: UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false))
        // Replace any earlier registration for the same job (loop re-arms).
        center.removePendingNotificationRequests(withIdentifiers: [identifier(jobId)])
        center.add(request)
    }

    /// Both queues: a notification that already fired (app was backgrounded
    /// past the deadline) is only removable from the delivered list.
    static func cancel(jobId: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier(jobId)])
        center.removeDeliveredNotifications(withIdentifiers: [identifier(jobId)])
    }
}

extension AgentJobTarget {
    /// The session a notification tap should open for this target.
    var sessionIdForNavigation: String? {
        switch self {
        case .new: return nil
        case .followUp(let sid): return sid
        case .rerun(let sid, _): return sid
        case .childOfCurrent(let parent, _): return parent
        }
    }
}

// BEGIN ScheduledFireClaim
/// [T-sched-run-now] Pure rules behind the pill's "Run now" and the one claim
/// every fire of a scheduled job takes. Foundation-only:
/// MinisTests/Standalone/ScheduledRunNowTests.swift compiles this block.
enum ScheduledFireClaim {
    enum Kind: Equatable { case once, loop, cron, onCompletion, immediate }

    /// What "Run now" is decided on, read live from the job.
    struct Facts: Equatable {
        var isEnabled: Bool
        /// Still scheduled (not finished / cancelled).
        var isPending: Bool
        /// A fire has been claimed and has not returned.
        var fireInFlight: Bool
        /// A run of this job is in progress in its chat, or waiting in the
        /// chat's prompt queue.
        var isRunningOrQueued: Bool
        /// The job is counting down to a known time.
        var hasTimedNextFire: Bool
        var kind: Kind
    }

    /// The pending -> firing claim: true exactly once until it is released
    /// (the flag is cleared when the fire returns).
    static func claim(_ inFlight: inout Bool) -> Bool {
        guard !inFlight else { return false }
        inFlight = true
        return true
    }

    /// "Run now" exists only while the pill counts down to a timed run that
    /// has not started: a one-shot, a loop or a cron. Not for an
    /// on-completion job (it waits on another job's result) or an immediate
    /// one (it is already firing).
    static func canRunNow(_ f: Facts) -> Bool {
        guard f.isEnabled, f.isPending, !f.fireInFlight, !f.isRunningOrQueued, f.hasTimedNextFire else {
            return false
        }
        switch f.kind {
        case .once, .loop, .cron: return true
        case .onCompletion, .immediate: return false
        }
    }

    /// The tap is for the run the menu showed: none fired or skipped since.
    /// nil (no expectation, e.g. a caller without a menu) always matches.
    static func isSameRun(expected: Int?, current: Int) -> Bool {
        expected.map { $0 == current } ?? true
    }

    /// Where to search for a cron job's next run after a fire. A timer fire
    /// happens at its slot, so this is a minute after now, as it always was;
    /// "Run now" fires a slot early, and searching from now would plan that
    /// same slot again.
    static func cronSearchStart(now: Date, consumedSlot: Date) -> Date {
        max(now, consumedSlot).addingTimeInterval(60)
    }
}
// END ScheduledFireClaim

// MARK: - Persistence  [T-sched-persist]

// BEGIN ScheduledJobPersistence
/// [T-sched-persist] A scheduled job as written to disk. Only what is needed
/// to rebuild and re-arm it: the CLI parameters, the counters, and where the
/// schedule stood. Live-only state (tasks, run sessions, fire logs) is not
/// kept.
struct ScheduledJobRecord: Codable, Equatable {
    enum Trigger: Codable, Equatable {
        case once(after: TimeInterval)
        case loop(interval: TimeInterval, count: Int?)
        case cron(hour: Int, minute: Int, days: [Int], start: Date?, end: Date?)
        case onCompletion(ofJobId: String)
    }

    enum Target: Codable, Equatable {
        case new
        case followUp(sessionId: String)
        case rerun(sessionId: String, messageId: String)
        case childOfCurrent(parentSessionId: String, parentToolUseId: String?)
    }

    var id: String
    var label: String?
    var title: String
    var origin: String
    var trigger: Trigger
    var target: Target
    var prompt: String?
    var followsUpParent: Bool
    var thenTemplate: String?
    var isEnabled: Bool
    var remaining: Int?
    var skippedCount: Int
    var firedCount: Int
    var lastFireOk: Bool?
    var nextFireAt: Date?
    /// Set while a fire is being handed over; a record that still carries it
    /// at launch was killed mid-fire.
    var firingStartedAt: Date?
    var createdAt: Date
    var modelEntryId: String?
    var thinkingLevel: String?
    var presetToolCall: ScheduledPresetToolCall?
    var creatorSessionId: String?
}

struct ScheduledJobFile: Codable, Equatable {
    var version = 1
    var jobs: [ScheduledJobRecord]
}

/// [T-sched-persist] What a launch does with each record. Pure.
enum ScheduledJobRecovery {
    enum Plan: Equatable {
        /// Do not restore.
        case drop(reason: String)
        /// Restore into the list, disabled, unarmed.
        case keepDisabled
        /// Re-arm with this first fire (nil: an event trigger, armed as-is).
        case arm(at: Date?)
        /// A run was missed while the app was not running: fire it once
        /// shortly after launch, then continue the schedule.
        case catchUp
    }

    /// A calendar run missed by up to this much is still run on launch;
    /// older ones are skipped for the next calendar time (Android skips
    /// every missed calendar time; a short grace keeps "Minis was killed at
    /// 7:59, reopened at 8:10" from losing the 8:00 run).
    static let cronLateWindow: TimeInterval = 30 * 60

    /// Counters after a fire the previous process started but may not have
    /// counted: a record killed mid-fire counts that fire once.
    static func settledCounters(_ r: ScheduledJobRecord) -> (fired: Int, remaining: Int?) {
        guard r.firingStartedAt != nil else { return (r.firedCount, r.remaining) }
        return (r.firedCount + 1, r.remaining.map { max(0, $0 - 1) })
    }

    /// `nextCron(after)` is the first calendar time strictly after `after`.
    static func plan(_ r: ScheduledJobRecord, now: Date, upstreamRestored: Bool,
                     nextCron: (Date) -> Date?) -> Plan {
        guard r.isEnabled else { return .keepDisabled }
        let interrupted = r.firingStartedAt
        switch r.trigger {
        case .once(let after):
            if interrupted != nil { return .drop(reason: "its run started before the app was stopped") }
            let at = r.nextFireAt ?? r.createdAt.addingTimeInterval(after)
            return at > now ? .arm(at: at) : .catchUp
        case .loop(let interval, _):
            if let rem = settledCounters(r).remaining, rem <= 0 {
                return .drop(reason: "its runs are used up")
            }
            var next = r.nextFireAt ?? r.createdAt.addingTimeInterval(interval)
            if let started = interrupted { next = max(next, started.addingTimeInterval(interval)) }
            return next > now ? .arm(at: next) : .catchUp
        case .cron:
            var slot = r.nextFireAt
            if let started = interrupted {
                // The slot being fired was used up by the interrupted run.
                slot = nextCron(max(r.nextFireAt ?? started, started))
            } else if slot == nil {
                slot = nextCron(now)
            }
            guard let s = slot else { return .drop(reason: "no calendar time left") }
            if s > now { return .arm(at: s) }
            if now.timeIntervalSince(s) <= cronLateWindow { return .catchUp }
            guard let next = nextCron(now) else { return .drop(reason: "no calendar time left") }
            return .arm(at: next)
        case .onCompletion:
            return upstreamRestored ? .arm(at: nil) : .drop(reason: "the job it waits for is gone")
        }
    }
}
// END ScheduledJobPersistence

extension ScheduledJobRecord.Trigger {
    init?(_ t: AgentJobTrigger) {
        switch t {
        case .immediate: return nil
        case .once(let after): self = .once(after: after)
        case .loop(let interval, let count): self = .loop(interval: interval, count: count)
        case .cron(let h, let m, let days, let start, let end):
            self = .cron(hour: h, minute: m, days: days.sorted(), start: start, end: end)
        case .onCompletion(let id): self = .onCompletion(ofJobId: id)
        }
    }

    var agentTrigger: AgentJobTrigger? {
        switch self {
        case .once(let after): return .once(after: after)
        case .loop(let interval, let count): return .loop(interval: interval, count: count)
        case .cron(let h, let m, let days, let start, let end):
            return .cron(hour: h, minute: m, days: Set(days), start: start, end: end)
        case .onCompletion(let id): return .onCompletion(ofJobId: id)
        }
    }
}

extension ScheduledJobRecord.Target {
    init(_ t: AgentJobTarget) {
        switch t {
        case .new: self = .new
        case .followUp(let sid): self = .followUp(sessionId: sid)
        case .rerun(let sid, let mid): self = .rerun(sessionId: sid, messageId: mid)
        case .childOfCurrent(let p, let tool): self = .childOfCurrent(parentSessionId: p, parentToolUseId: tool)
        }
    }

    var agentTarget: AgentJobTarget {
        switch self {
        case .new: return .new
        case .followUp(let sid): return .followUp(sessionId: sid)
        case .rerun(let sid, let mid): return .rerun(sessionId: sid, messageId: mid)
        case .childOfCurrent(let p, let tool): return .childOfCurrent(parentSessionId: p, parentToolUseId: tool)
        }
    }
}

/// [T-sched-persist] Scheduled jobs on disk, so a timer outlives the app
/// process. The registry stays the live source of truth; this mirrors its
/// scheduled jobs into `Library/MinisChat/scheduled-jobs.json` and rebuilds
/// them once per launch.
///
/// Persisted: jobs made by `minis-scheduled` / Shortcuts (not delegate_task
/// runs) with a timer or completion trigger, while pending or running.
/// Finished, cancelled and deleted jobs drop out of the file with the next
/// save.
@MainActor
final class ScheduledJobStore {
    static let shared = ScheduledJobStore()
    private init() {}

    private let logger = AppLogger(category: "ScheduledJobStore")
    /// No save until the launch restore has run: an early save would replace
    /// the file with whatever is registered so far and lose the rest.
    private(set) var restored = false
    /// A restore is queued on ProtectedDataGate.
    private var restoreArmed = false
    private var saveTask: Task<Void, Never>?
    private var lastWritten: Data?
    /// Job id -> when its in-progress fire started (see `fireStarted`).
    private var firing: [String: Date] = [:]
    /// Delay before a catch-up fire, so the launch settles first.
    static let catchUpDelay: TimeInterval = 10

    var fileURL: URL {
        let library = AppDirectories.library
        return library.appendingPathComponent("MinisChat/scheduled-jobs.json")
    }

    static func isPersisted(_ job: AgentJob) -> Bool {
        job.origin != .tool && job.trigger != .immediate
            && (job.state == .pending || job.state == .running)
    }

    func record(for job: AgentJob) -> ScheduledJobRecord? {
        guard Self.isPersisted(job), let trigger = ScheduledJobRecord.Trigger(job.trigger) else { return nil }
        var followsUpParent = false
        var template: String?
        if case .followUpParent(let t) = job.then { followsUpParent = true; template = t }
        return ScheduledJobRecord(
            id: job.id, label: job.label, title: job.title, origin: job.origin.rawValue,
            trigger: trigger, target: ScheduledJobRecord.Target(job.target), prompt: job.prompt,
            followsUpParent: followsUpParent, thenTemplate: template,
            isEnabled: job.isEnabled, remaining: job.remaining, skippedCount: job.skippedCount,
            firedCount: job.firedCount, lastFireOk: job.lastFireOk, nextFireAt: job.nextFireAt,
            firingStartedAt: firing[job.id], createdAt: job.createdAt,
            modelEntryId: job.modelEntryId, thinkingLevel: job.thinkingLevel?.rawValue,
            presetToolCall: job.presetToolCall, creatorSessionId: job.creatorSessionId)
    }

    // MARK: Save

    /// Coalesce the burst of changes one action makes into one write.
    func scheduleSave() {
        guard restored, saveTask == nil else { return }
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            self?.saveTask = nil
            self?.saveNow()
        }
    }

    func saveNow() {
        guard restored else { return }
        let records = AgentJobRegistry.shared.list().compactMap { record(for: $0) }
            .sorted { $0.createdAt < $1.createdAt }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(ScheduledJobFile(jobs: records)), data != lastWritten else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            lastWritten = data
            logger.debug("[SchedPersist] saved \(records.count) job(s)")
        } catch {
            logger.error("[SchedPersist] save failed: \(error.localizedDescription)")
        }
    }

    /// A fire is about to hand its prompt over: written at once.
    func fireStarted(_ job: AgentJob) {
        firing[job.id] = Date()
        if Self.isPersisted(job) { saveNow() }
    }

    func fireEnded(_ job: AgentJob) {
        guard firing.removeValue(forKey: job.id) != nil else { return }
        scheduleSave()
    }

    // MARK: Restore

    /// Rebuild and re-arm the jobs of the previous process. Once per launch;
    /// later calls do nothing.
    ///
    /// [FIX-261019-19] Before the first unlock after a reboot the file exists
    /// but cannot be read. That used to count as "no saved jobs": `restored`
    /// was set and the (empty) registry saved over the file, so every
    /// scheduled task was gone. Now the restore waits for protected data and
    /// nothing is saved until it has run.
    func restoreAtLaunch(now: Date = Date()) {
        guard !restored else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let read = ProtectedFile.decode(ScheduledJobFile.self, from: fileURL, decoder: decoder)
        let file: ScheduledJobFile
        switch ProtectedLoadDecision.decide(read, protectedDataAvailable: ProtectedDataGate.isAvailable) {
        case .wait(let why):
            logger.warning("[SchedPersist] saved scheduled jobs not readable yet (\(why)) — restore waits for the unlock; nothing is saved until then")
            if !restoreArmed {
                restoreArmed = true
                ProtectedDataGate.whenAvailable("scheduled jobs") { [weak self] in
                    self?.restoreArmed = false
                    self?.restoreAtLaunch()
                }
            }
            return
        case .startEmpty:
            logger.info("[SchedPersist] no saved scheduled jobs")
            restored = true
            saveNow()
            return
        case .setAsideCorrupt(let why):
            let aside = fileURL.appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.moveItem(at: fileURL, to: aside)
            logger.error("[SchedPersist] saved scheduled jobs undecodable (\(why)) — kept as \(aside.lastPathComponent), not restored")
            restored = true
            saveNow()
            return
        case .use(let f):
            file = f
        }
        defer {
            restored = true
            saveNow()
        }
        let ids = Set(file.jobs.map(\.id))
        let registry = AgentJobRegistry.shared
        var restoredCount = 0, caughtUp = 0, dropped = 0
        for r in file.jobs {
            let upstreamRestored: Bool = {
                if case .onCompletion(let up) = r.trigger { return ids.contains(up) }
                return false
            }()
            let plan = ScheduledJobRecovery.plan(r, now: now, upstreamRestored: upstreamRestored) { after in
                guard case .cron(let h, let m, let days, let start, let end) = r.trigger else { return nil }
                return ScheduledJobRunner.nextCronDate(hour: h, minute: m, days: Set(days), start: start, end: end,
                                                       from: after.addingTimeInterval(60))
            }
            if case .drop(let reason) = plan {
                logger.info("[SchedPersist] not restoring job \(r.id.prefix(8)) \(r.trigger): \(reason)")
                dropped += 1
                continue
            }
            let counters = ScheduledJobRecovery.settledCounters(r)
            if r.firingStartedAt != nil {
                logger.info("[SchedPersist] job \(r.id.prefix(8)) was stopped mid-fire — counted that run, not running it again")
            }
            guard let job = registry.restoreScheduled(r, firedCount: counters.fired, remaining: counters.remaining) else {
                continue
            }
            restoredCount += 1
            switch plan {
            case .keepDisabled, .drop:
                break
            case .arm(let at):
                ScheduledJobRunner.arm(job, firstFireAt: at)
            case .catchUp:
                caughtUp += 1
                logger.info("[SchedPersist] job \(r.id.prefix(8)) missed its run at \(r.nextFireAt.map { ScheduledJobRunner.iso($0) } ?? "?") while the app was not running — catching up")
                ScheduledJobRunner.arm(job, firstFireAt: now.addingTimeInterval(Self.catchUpDelay))
            }
        }
        logger.info("[SchedPersist] restored \(restoredCount) scheduled job(s) (catch-up \(caughtUp), dropped \(dropped)) from \(file.jobs.count) saved")
        registry.jobsDidChange()
    }
}
