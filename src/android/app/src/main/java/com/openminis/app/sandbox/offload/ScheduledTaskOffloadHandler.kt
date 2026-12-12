package com.openminis.app.sandbox.offload

import android.content.Context
import com.openminis.app.logging.AppLogger
import com.openminis.app.sandbox.NativeOffloadHandler
import com.openminis.app.sandbox.NativeOffloadRequest
import com.openminis.app.sandbox.NativeOffloadResult
import com.openminis.app.scheduled.PrefilledToolCall
import com.openminis.app.scheduled.ScheduledRepeatMode
import com.openminis.app.scheduled.ScheduledTargetMode
import com.openminis.app.scheduled.ScheduledTargetDelivery
import com.openminis.app.scheduled.ScheduledTask
import com.openminis.app.scheduled.ScheduledTaskManager
import com.openminis.app.scheduled.ScheduledTriggerKind
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import java.util.Calendar

/**
 * [T-android-scheduled-tasks-full] minis-scheduled — CLI surface for the
 * Scheduled Tasks feature, exposing the same option set as the editor UI and
 * the iOS Shortcuts intents so the agent can create / inspect / fire timed
 * AI actions from a prompt.
 *
 *   minis-scheduled list
 *   minis-scheduled create --prompt "..." | --prompt-file <path> [--label L]
 *                          [--after 30m] | [--interval 10m [--count N]]
 *                          | [--time HH:MM [--repeat once|daily|weekdays|custom --days mon,tue,...]]
 *                          | [--trigger on-completion --of <taskId|jobId>]
 *                          [--target new|follow-up|rerun]
 *                          [--session <id>] [--message <id>]
 *                          [--model entry:<id>|group:<id or name>|<group name>|<modelId>] [--thinking off|low|medium|high|xhigh|max|ultra]
 *                          [--command "<cmd>" [--command-timeout 2m]]   (alias --shell)
 *                          [--tool <name> --tool-args '<json>']
 *                          [--start YYYY-MM-DD] [--end YYYY-MM-DD]
 *                          [--disabled]
 *   minis-scheduled delete --id <taskId>
 *   minis-scheduled enable  --id <taskId>
 *   minis-scheduled disable --id <taskId>
 *   minis-scheduled run     --id <taskId>     (fire immediately, off-schedule)
 *   minis-scheduled result  --id <taskId|label> (the latest fire's status + answer; never waits)
 *
 * Target modes mirror iOS App Intents:
 *   new        ≈ SendPrompt(no session)   — run prompt in a fresh chat
 *   follow-up  ≈ FollowUpSession           — append prompt to --session
 *   rerun      ≈ RetryRun                  — re-run --session from --message
 *
 * [T-android-scheduled-triggers] Triggers follow iOS ScheduledOffload
 * (8b315deba): --after (once, relative), --interval/--count (loop),
 * --time (calendar), --trigger on-completion --of (after another task or agent
 * job), inferred when --trigger is omitted. One Android difference is kept on
 * purpose: `--time` without --trigger/--repeat still means ONCE, as it always
 * has here; an explicit `--trigger cron` defaults to daily, as on iOS.
 *
 * [T-scheduled-tool-prefill] `--command` / `--tool` prefill a tool call: it is
 * executed when the task fires, before the model is asked anything, and the
 * model receives it already answered — one model request instead of two.
 * `--prompt` then says what to do with the result.
 */
class ScheduledTaskOffloadHandler(private val context: Context) : NativeOffloadHandler {

    private val manager get() = ScheduledTaskManager(context)

    override fun handle(request: NativeOffloadRequest): NativeOffloadResult {
        val args = OffloadArgs(
            request.argv.drop(1),
            booleanFlags = setOf("disabled", "h", "help"),
        )
        // [T-offload-defaults-batch-android] Help only on explicit
        // --help/-h; no subcommand defaults to `list`.
        if (args.hasFlag("h", "help")) {
            return NativeOffloadResult(0, HELP)
        }
        return try {
            when (val sub = args.positional.firstOrNull() ?: "list") {
                "list" -> handleList()
                "create", "add" -> {
                    // [T-offload-caller-session] The chat a default (follow-up)
                    // job belongs to and fires into: the session whose files
                    // this shell sees, i.e. the PARENT chat for a sub agent.
                    // The raw MINIS_CHAT_SESSION_ID is the helper's own hidden
                    // session, so a task created from a sub agent fired into a
                    // chat the user never sees while `create` still reported
                    // "IN THIS CHAT". iOS resolves the caller the same way
                    // (7effb6f2f; a helper runs under its parent's fs_context).
                    val caller = OffloadCallerSession.resolve(request.sessionId)
                    AppLogger.info(TAG, "create caller=${caller.sid?.take(8) ?: "nil"} via=${caller.source}")
                    handleCreate(args, caller.sid) { path ->
                        // [FEAT-261111-07] Resolved like the shell sees it: its
                        // cwd, and the caller chat's own /var/minis mounts.
                        readPromptFile(path, request.cwd, caller.sid ?: request.sessionId)
                    }
                }
                "delete", "remove", "rm" -> handleDelete(args)
                "enable" -> handleSetEnabled(args, true)
                "disable" -> handleSetEnabled(args, false)
                "run" -> handleRun(args)
                "result" -> handleResult(args)
                else -> NativeOffloadResult(2, "minis-scheduled: unknown subcommand '$sub'\n$HELP")
            }
        } catch (e: IllegalArgumentException) {
            NativeOffloadResult(2, "minis-scheduled: ${e.message}")
        } catch (e: Throwable) {
            AppLogger.warning(TAG, "handle failed: ${e.message}")
            NativeOffloadResult(1, "minis-scheduled: ${e.message}")
        }
    }

    private fun handleList(): NativeOffloadResult {
        val arr = JSONArray()
        for (t in manager.list()) arr.put(taskJson(t))
        val out = JSONObject().put("tasks", arr).put("count", arr.length())
        return NativeOffloadResult(0, out.toString(2))
    }

    /**
     * [T-android-scheduled-triggers] The parsed trigger, ready to go into a
     * [ScheduledTask]. Calendar fields keep their defaults for the relative
     * kinds (the row still stores an hour/minute; nothing reads it).
     */
    internal data class Trigger(
        val kind: ScheduledTriggerKind,
        val hour: Int = 9,
        val minute: Int = 0,
        val repeat: ScheduledRepeatMode = ScheduledRepeatMode.ONCE,
        val customDays: Set<Int> = emptySet(),
        val delaySec: Long? = null,
        val intervalSec: Long? = null,
        val maxFires: Int? = null,
        val onCompletionOf: String? = null,
    )

    private fun handleCreate(
        args: OffloadArgs,
        callerSessionId: String?,
        readPromptFile: (String) -> String,
    ): NativeOffloadResult {
        val label = args.get("label", "l") ?: ""
        val trigger = parseTrigger(args) { ofRaw -> resolveUpstream(ofRaw) }
        val thinking = parseThinking(args.get("thinking"))
        // [T-android-scheduled-default-follow-up] Without --target, a task
        // created inside a chat fires back into that chat (iOS c32dda5a7).
        val (target, defaulted) = resolveTarget(args, callerSessionId)
        val prompt = promptSource(args)?.let { readPromptFile(it) } ?: args.get("prompt", "p") ?: ""
        if (target !is ScheduledTargetMode.RerunMessage && prompt.isBlank()) {
            throw IllegalArgumentException(
                if (args.get("prompt-file") != null) "--prompt-file is empty" else "--prompt required (except for rerun target)",
            )
        }
        val prefill = parsePrefill(args, label)
        if (prefill != null && target is ScheduledTargetMode.RerunMessage) {
            throw IllegalArgumentException("--command/--tool cannot be used with the rerun target (it replays an existing message)")
        }
        // [OpenMinis#445] Resolved and checked now, stored as the binding the
        // task editor writes; the raw string used to be kept as a model id and
        // silently fell back to the default model when it matched nothing.
        val model = args.get("model", "m")?.let { raw ->
            if (target !is ScheduledTargetMode.NewSession) {
                throw IllegalArgumentException(
                    "--model only applies to --target new; a follow-up or rerun runs in an existing chat and keeps that chat's model",
                )
            }
            resolveModel(raw)
        }
        val task = manager.create(
            ScheduledTask(
                label = label,
                timeOfDayHour = trigger.hour,
                timeOfDayMinute = trigger.minute,
                repeatMode = trigger.repeat,
                customDays = trigger.customDays,
                prompt = prompt,
                targetMode = target,
                modelId = model?.modelId,
                modelBinding = model?.bindingJson,
                thinkingLevel = thinking,
                prefillToolCall = prefill,
                enabled = !args.hasFlag("disabled"),
                startDateMs = args.get("start")?.let { parseDate(it) },
                endDateMs = args.get("end")?.let { parseDate(it) },
                triggerKind = trigger.kind,
                delaySec = trigger.delaySec,
                intervalSec = trigger.intervalSec,
                maxFires = trigger.maxFires,
                onCompletionOf = trigger.onCompletionOf,
                // [T-scheduled-active-session-android] The chat running the CLI,
                // so a follow-up aimed back at it keeps it processing.
                creatorSessionId = callerSessionId,
            ),
        )
        val destination = when (target) {
            is ScheduledTargetMode.AppendToSession -> ScheduledTargetDelivery.Destination.FollowUp(
                target.sessionId, sessionTitle(target.sessionId), target.sessionId == callerSessionId,
            )
            is ScheduledTargetMode.RerunMessage -> ScheduledTargetDelivery.Destination.Rerun(
                target.sessionId, target.messageId, sessionTitle(target.sessionId),
            )
            else -> ScheduledTargetDelivery.Destination.NewChat(label.ifBlank { null })
        }
        val out = JSONObject()
            .put("created", taskJson(task))
            .put("delivery", ScheduledTargetDelivery.sentence(destination, defaulted))
            .put("deliveryTarget", JSONObject(ScheduledTargetDelivery.summary(destination, defaulted)))
        // [FEAT-261111-06] Appended: the chat every fire lands in, when it is
        // known now (follow-up, rerun). `--target new` makes its chat at fire
        // time, so it has none here; `result` names it after the fire.
        createdSessionId(target)?.let { out.put("sessionId", it) }
        return NativeOffloadResult(0, out.toString(2))
    }

    /**
     * [T-android-scheduled-triggers] `--of`: a scheduled task (by id, or by
     * label as iOS accepts for --id) or a live agent job (a background sub
     * agent's job_id). Anything else is refused at create time: a typo would
     * otherwise leave a task that silently never fires.
     */
    private fun resolveUpstream(raw: String): String {
        taskByIdOrLabel(raw, "--of")?.let { return it.id }
        if (com.openminis.app.agent.jobs.AgentJobRegistry.job(raw) != null) return raw
        throw IllegalArgumentException("--of: no scheduled task or agent job with id or label '$raw' (see `minis-scheduled list`)")
    }

    /** A task by id, else by a label only one task has; null when neither matches. */
    private fun taskByIdOrLabel(raw: String, flag: String): ScheduledTask? {
        val tasks = manager.list()
        tasks.firstOrNull { it.id == raw }?.let { return it }
        val byLabel = tasks.filter { it.label == raw }
        if (byLabel.size > 1) throw IllegalArgumentException("$flag '$raw' matches ${byLabel.size} tasks by label; use its id")
        return byLabel.firstOrNull()
    }

    private fun handleDelete(args: OffloadArgs): NativeOffloadResult {
        val id = args.get("id") ?: throw IllegalArgumentException("--id required")
        if (manager.get(id) == null) return NativeOffloadResult(1, "minis-scheduled: no task with id=$id")
        manager.delete(id)
        return NativeOffloadResult(0, JSONObject().put("deleted", id).toString())
    }

    private fun handleSetEnabled(args: OffloadArgs, enabled: Boolean): NativeOffloadResult {
        val id = args.get("id") ?: throw IllegalArgumentException("--id required")
        if (manager.get(id) == null) return NativeOffloadResult(1, "minis-scheduled: no task with id=$id")
        manager.setEnabled(id, enabled)
        return NativeOffloadResult(0, JSONObject().put("id", id).put("enabled", enabled).toString())
    }

    private fun handleRun(args: OffloadArgs): NativeOffloadResult {
        val id = args.get("id") ?: throw IllegalArgumentException("--id required")
        val task = manager.get(id) ?: return NativeOffloadResult(1, "minis-scheduled: no task with id=$id")
        // Fire immediately, off-schedule. Blocks until the agent loop finishes
        // (ScheduledAgentRunner waits internally). Mirrors the editor "Run now".
        val sessionId = runBlocking {
            com.openminis.app.scheduled.ScheduledAgentRunner.run(context, task)
        }
        val out = JSONObject()
            .put("id", id)
            .put("ran", sessionId != null)
            .apply { if (sessionId != null) put("sessionId", sessionId) }
        return NativeOffloadResult(if (sessionId != null) 0 else 1, out.toString(2))
    }

    /**
     * [FEAT-261111-07] `--prompt-file <path>`: the file's text, read once now
     * and stored as the task's prompt (a later edit of the file does not
     * change the task). Errors are plain usage errors (exit 2).
     */
    private fun readPromptFile(path: String, cwd: String, sessionId: String?): String =
        when (val r = OffloadGuestFile.read(context, path, cwd, sessionId, PROMPT_FILE_MAX_BYTES)) {
            is OffloadGuestFile.Result.Ok -> r.text
            is OffloadGuestFile.Result.Err -> throw IllegalArgumentException("--prompt-file ${r.message}")
        }

    /**
     * [FEAT-261111-05] `result --id <id|label>`: the most recent fire's status
     * and its full answer, read from the session's messages. Never waits:
     * a fire still running answers `running` (ref OpenMinis/OpenMinis#514).
     */
    private fun handleResult(args: OffloadArgs): NativeOffloadResult {
        if (args.hasFlag("id")) throw IllegalArgumentException("--id needs a value")
        val raw = args.get("id") ?: throw IllegalArgumentException("--id required")
        val task = taskByIdOrLabel(raw, "--id") ?: return NativeOffloadResult(1, "minis-scheduled: no task with id=$raw")
        val state = com.openminis.app.scheduled.ScheduledResult.state(task, liveRunning(task.id))
        val out = JSONObject()
            .put("id", task.id)
            .put("label", task.label)
            .put("status", state.status)
        state.sessionId?.let { out.put("sessionId", it) }
        state.firedAt?.let { out.put("firedAt", it) }
        state.finishedAt?.let { out.put("finishedAt", it) }
        state.error?.let { out.put("error", it) }
        if (!task.enabled && state.hasRun) out.put("disabled", true)
        val ended = state.status == com.openminis.app.scheduled.ScheduledResult.DONE ||
            state.status == com.openminis.app.scheduled.ScheduledResult.FAILED
        val sid = state.sessionId
        if (ended && sid != null) {
            fireText(task, sid, state.firedAt)?.let { full ->
                val (text, cut) = com.openminis.app.scheduled.ScheduledResult.capUtf8(full)
                out.put("text", text)
                if (cut) out.put("truncated", true)
            }
        }
        return NativeOffloadResult(0, out.toString(2))
    }

    private fun liveRunning(taskId: String): Boolean =
        (com.openminis.app.scheduled.ScheduledSessionHold.runningTaskIds.value[taskId] ?: 0) > 0

    /** The fire's answer from its session, or null (session gone, no answer, repository not ready). */
    private fun fireText(task: ScheduledTask, sessionId: String, firedAt: Long?): String? {
        val repo = (context.applicationContext as? com.openminis.app.MinisApp)?.chatRepositoryOrNull ?: return null
        val rows = runBlocking { repo.dao.loadMessages(sessionId) }.map { it.role to it.partsJson }
        return com.openminis.app.scheduled.ScheduledResult.fireText(
            rows, task.id, firedAt, rerun = task.targetMode is ScheduledTargetMode.RerunMessage,
        )
    }

    /**
     * [T-android-scheduled-default-follow-up] The target mode and whether it was
     * defaulted. Where fires land is settled here, at create time: an explicit
     * follow-up to a session that does not exist is an error (instead of a
     * failure on every fire), and a DEFAULTED follow-up whose caller session is
     * gone falls back to `new`.
     */
    private fun resolveTarget(args: OffloadArgs, callerSessionId: String?): Pair<ScheduledTargetMode, Boolean> {
        val session = args.get("session", "s")
        val (target, defaulted) = ScheduledTargetDelivery.resolveTarget(args.get("target"), session, callerSessionId)
        return when (target) {
            "new" -> ScheduledTargetMode.NewSession to defaulted
            "follow-up", "followup", "follow" -> {
                val sid = session ?: callerSessionId
                    ?: throw IllegalArgumentException("--session required for follow-up target")
                when {
                    sessionExists(sid) -> ScheduledTargetMode.AppendToSession(sid) to defaulted
                    defaulted -> ScheduledTargetMode.NewSession to true
                    else -> throw IllegalArgumentException("no chat session with id=$sid for the follow-up target")
                }
            }
            "rerun", "re-run", "retry" -> {
                if (args.hasFlag("message")) throw IllegalArgumentException("--message needs a value")
                rerunTarget(session, args.get("message"), callerSessionId, rerunLookup()) to defaulted
            }
            else -> throw IllegalArgumentException("--target must be follow-up|new|rerun")
        }
    }

    private fun resolveModel(raw: String): com.openminis.app.scheduled.ScheduledModelSource.Resolved {
        val repo = (context.applicationContext as? com.openminis.app.MinisApp)?.providerRepositoryOrNull
            ?: throw IllegalStateException("--model: model settings are not loaded yet; try again")
        val cfg = repo.config.value
        return com.openminis.app.scheduled.ScheduledModelSource.resolve(
            raw,
            com.openminis.app.scheduled.ScheduledModelSource.entryRefs(cfg.modelEntries, repo.allVisibleEntries()),
            com.openminis.app.scheduled.ScheduledModelSource.groupRefs(cfg.modelGroups),
        )
    }

    private fun sessionEntity(id: String) =
        (context.applicationContext as? com.openminis.app.MinisApp)?.chatRepositoryOrNull?.let { repo ->
            runBlocking { repo.getSession(id) }
        }

    /**
     * [FIX-261130-02] The rerun check's view of the database: a session's
     * messages as (id, role), null when there is no such session. Null itself
     * when the repository is not ready (the check is then skipped, as
     * [sessionExists] does: never refuse on a guess).
     */
    private fun rerunLookup(): ((String) -> List<RerunRow>?)? {
        val repo = (context.applicationContext as? com.openminis.app.MinisApp)?.chatRepositoryOrNull ?: return null
        return { sid ->
            runBlocking {
                if (repo.getSession(sid) == null) {
                    null
                } else {
                    repo.dao.loadMessages(sid).map { m ->
                        RerunRow(
                            m.id, m.role,
                            hasText = !com.openminis.app.debug.HeadlessChatRunner.extractText(m.partsJson).isNullOrBlank(),
                        )
                    }
                }
            }
        }
    }

    /** Unknown (repository not ready) counts as existing: never refuse on a guess. */
    private fun sessionExists(id: String): Boolean {
        val repo = (context.applicationContext as? com.openminis.app.MinisApp)?.chatRepositoryOrNull ?: return true
        return runBlocking { repo.getSession(id) } != null
    }

    private fun sessionTitle(id: String): String? = sessionEntity(id)?.title?.takeIf { it.isNotBlank() }

    /** YYYY-MM-DD → local start-of-day epoch ms. */
    private fun parseDate(s: String): Long {
        val parts = s.split("-")
        require(parts.size == 3) { "--start/--end must be YYYY-MM-DD" }
        val y = parts[0].toInt(); val mo = parts[1].toInt(); val d = parts[2].toInt()
        return Calendar.getInstance().apply {
            clear(); set(y, mo - 1, d, 0, 0, 0)
        }.timeInMillis
    }

    private fun taskJson(t: ScheduledTask): JSONObject = JSONObject().apply {
        put("id", t.id)
        put("label", t.label)
        put("time", "%02d:%02d".format(t.timeOfDayHour, t.timeOfDayMinute))
        put("repeat", t.repeatMode.name.lowercase())
        if (t.customDays.isNotEmpty()) put("days", JSONArray(t.customDays.toList()))
        put("prompt", t.prompt)
        put("target", t.targetMode.encode())
        // [T-android-scheduled-triggers] The trigger in the CLI's own words.
        put(
            "trigger",
            when (t.triggerKind) {
                ScheduledTriggerKind.CALENDAR -> if (t.repeatMode == ScheduledRepeatMode.ONCE) "once" else "cron"
                ScheduledTriggerKind.AFTER -> "once"
                ScheduledTriggerKind.INTERVAL -> "loop"
                ScheduledTriggerKind.ON_COMPLETION -> "on-completion"
            },
        )
        t.delaySec?.let { put("afterSec", it) }
        t.intervalSec?.let { put("intervalSec", it) }
        t.maxFires?.let { put("count", it) }
        t.remainingFires?.let { put("remaining", it) }
        t.onCompletionOf?.let { put("of", it) }
        if (t.usesAnchor) put("firedCount", t.triggeredCount ?: 0)
        t.thinkingLevel?.let { put("thinking", it.name.lowercase()) }
        com.openminis.app.scheduled.ScheduledModelSource.display(t.modelBinding, t.modelId)?.let { put("model", it) }
        t.prefillToolCall?.let { put("prefillTool", it.toJson()) }
        put("enabled", t.enabled)
        t.nextTriggerMs()?.let { put("nextTriggerMs", it) }
        if (t.startDateMs != null) put("startDateMs", t.startDateMs)
        if (t.endDateMs != null) put("endDateMs", t.endDateMs)
        if (t.lastFiredAt != null) put("lastFiredAt", t.lastFiredAt)
        if (t.lastResultPreview != null) put("lastResultPreview", t.lastResultPreview)
        if (t.lastResultSessionId != null) put("lastResultSessionId", t.lastResultSessionId)
        // [FEAT-261111-05] Appended: the latest fire's status (running / done /
        // failed) and when it ended, as `result` reports them.
        val state = com.openminis.app.scheduled.ScheduledResult.state(t, liveRunning(t.id))
        if (state.hasRun) put("lastRunStatus", state.status)
        state.finishedAt?.let { put("lastFinishedAt", it) }
    }

    /** [FIX-261130-04] One stored message as the rerun check sees it. */
    internal data class RerunRow(val id: String, val role: String, val hasText: Boolean = true)

    companion object {
        private const val TAG = "ScheduledTaskOffload"

        /** [FEAT-261111-07] `--prompt-file` size limit. */
        internal const val PROMPT_FILE_MAX_BYTES = 64 * 1024

        /**
         * [FEAT-261111-07] The `--prompt-file` path, or null when the prompt is
         * inline. Giving both, or the flag without a path, is an error.
         */
        internal fun promptSource(args: OffloadArgs): String? {
            if (args.hasFlag("prompt-file")) throw IllegalArgumentException("--prompt-file needs a path")
            val file = args.get("prompt-file") ?: return null
            if (args.get("prompt", "p") != null || args.hasFlag("prompt", "p")) {
                throw IllegalArgumentException("use either --prompt or --prompt-file, not both")
            }
            return file
        }

        /**
         * [FIX-261130-02] The rerun target, checked at create time. `--session`
         * defaults to the chat running the command, as on iOS (and as a
         * follow-up already does here). The session must exist and `--message`
         * must be one of its USER messages, by the `message_id` that
         * `minis-sessions-cli messages` prints (the database row id, which is
         * also what a fire replays). A wrong id used to be accepted and only
         * failed at every fire. [lookup] null (repository not ready) skips the
         * database checks.
         */
        internal fun rerunTarget(
            session: String?,
            message: String?,
            callerSessionId: String?,
            lookup: ((String) -> List<RerunRow>?)?,
        ): ScheduledTargetMode.RerunMessage {
            val sid = session?.trim()?.takeIf { it.isNotEmpty() } ?: callerSessionId
                ?: throw IllegalArgumentException(
                    "--session required for rerun target (or run it from inside a chat to re-run that chat). " +
                        "Find sessions with `minis-sessions-cli list`.",
                )
            val mid = message?.trim()?.takeIf { it.isNotEmpty() }
                ?: throw IllegalArgumentException(
                    "--message required for rerun target: the message_id of a role=user message, " +
                        "from `minis-sessions-cli messages --id $sid`",
                )
            if (lookup == null) return ScheduledTargetMode.RerunMessage(sid, mid)
            val messages = lookup(sid)
                ?: throw IllegalArgumentException(
                    "no chat session with id=$sid for the rerun target. Find sessions with `minis-sessions-cli list`.",
                )
            val row = messages.firstOrNull { it.id == mid }
                ?: throw IllegalArgumentException(
                    "--message $mid is not a message in session $sid. Use the message_id of a role=user message " +
                        "from `minis-sessions-cli messages --id $sid`",
                )
            val role = row.role
            if (role != "user") {
                throw IllegalArgumentException(
                    "--message $mid is a $role message; rerun replays a USER message. Use the message_id of a " +
                        "role=user message from `minis-sessions-cli messages --id $sid`",
                )
            }
            // [FIX-261130-04] The retry path re-runs a message's text; an
            // attachments-only message would fail on every fire.
            if (!row.hasText) {
                throw IllegalArgumentException(
                    "--message $mid has no text (attachments only), so it cannot be re-run. Use a user message " +
                        "with text from `minis-sessions-cli messages --id $sid`",
                )
            }
            return ScheduledTargetMode.RerunMessage(sid, mid)
        }

        /** [FEAT-261111-06] The session `create` reports: known for follow-up and rerun only. */
        internal fun createdSessionId(target: ScheduledTargetMode): String? = when (target) {
            is ScheduledTargetMode.AppendToSession -> target.sessionId
            is ScheduledTargetMode.RerunMessage -> target.sessionId
            else -> null
        }

        /** Loop floor, as iOS: a tighter loop is a runaway, not a schedule. */
        internal const val MIN_INTERVAL_SEC = 60L

        /**
         * [T-android-scheduled-triggers] Trigger from the CLI flags, following
         * iOS ScheduledOffloadBridge.create: an explicit --trigger wins,
         * otherwise --after -> once, --interval -> loop, --time -> calendar,
         * --of -> on-completion. [resolveOf] maps --of to a known id.
         */
        internal fun parseTrigger(args: OffloadArgs, resolveOf: (String) -> String): Trigger {
            for (name in listOf("after", "interval", "count", "of", "trigger")) {
                if (args.hasFlag(name)) throw IllegalArgumentException("--$name needs a value")
            }
            val kind = args.get("trigger")?.lowercase()
                ?: when {
                    args.get("after") != null -> "once"
                    args.get("interval") != null -> "loop"
                    args.get("time", "t") != null -> "calendar"
                    args.get("of") != null -> "on-completion"
                    else -> throw IllegalArgumentException(
                        "give a trigger: --after <dur> (once), --interval <dur> [--count N] (loop), " +
                            "--time HH:MM [--repeat ...] (at a time of day), or --trigger on-completion --of <taskId|jobId>",
                    )
                }
            return when (kind) {
                "once" -> {
                    val after = args.get("after")
                    when {
                        after != null -> {
                            val secs = parseDurationSec(after)?.takeIf { it >= 1 }
                                ?: throw IllegalArgumentException("--after must be a duration like 30m, 2h, 90s")
                            Trigger(ScheduledTriggerKind.AFTER, delaySec = secs.toLong())
                        }
                        args.get("time", "t") != null -> calendar(args, defaultRepeat = ScheduledRepeatMode.ONCE)
                        else -> throw IllegalArgumentException("once needs --after <duration> or --time HH:MM")
                    }
                }
                "loop" -> {
                    val secs = args.get("interval")?.let { parseDurationSec(it) }
                        ?.takeIf { it >= MIN_INTERVAL_SEC }
                        ?: throw IllegalArgumentException("--interval must be a duration of at least 60s (e.g. 10m)")
                    val count = args.get("count")?.let {
                        it.toIntOrNull()?.takeIf { n -> n >= 1 }
                            ?: throw IllegalArgumentException("--count must be a positive integer")
                    }
                    Trigger(ScheduledTriggerKind.INTERVAL, intervalSec = secs.toLong(), maxFires = count)
                }
                // Android's own spelling: --time alone keeps meaning once.
                "calendar" -> calendar(args, defaultRepeat = ScheduledRepeatMode.ONCE)
                // iOS's: an explicit cron repeats, daily unless told otherwise.
                "cron" -> calendar(args, defaultRepeat = ScheduledRepeatMode.DAILY)
                "on-completion", "oncompletion", "on_completion" -> {
                    val of = args.get("of")
                        ?: throw IllegalArgumentException("--of <taskId|jobId> required for the on-completion trigger")
                    Trigger(ScheduledTriggerKind.ON_COMPLETION, onCompletionOf = resolveOf(of))
                }
                else -> throw IllegalArgumentException("--trigger must be once|loop|cron|on-completion")
            }
        }

        private fun calendar(args: OffloadArgs, defaultRepeat: ScheduledRepeatMode): Trigger {
            val (hour, minute) = parseTime(
                args.get("time", "t") ?: throw IllegalArgumentException("--time HH:MM required"),
            )
            val repeat = args.get("repeat", "r")?.let { parseRepeat(it) } ?: defaultRepeat
            val customDays = if (repeat == ScheduledRepeatMode.CUSTOM) {
                parseDays(args.get("days") ?: throw IllegalArgumentException("--days required for custom repeat"))
            } else emptySet()
            return Trigger(ScheduledTriggerKind.CALENDAR, hour, minute, repeat, customDays)
        }

        /**
         * [T-android-scheduled-triggers] `--thinking`, validated rather than
         * coerced (iOS 993b0a5e0): a typo must not quietly run every fire at
         * the wrong level. null = leave it to the session, as before.
         */
        internal fun parseThinking(raw: String?): com.openminis.app.data.model.ThinkingLevel? {
            if (raw == null) return null
            return com.openminis.app.data.model.ThinkingLevel.parseOrNull(raw)
                ?: throw IllegalArgumentException(
                    "--thinking must be one of: " +
                        com.openminis.app.data.model.ThinkingLevel.entries.joinToString(", ") { it.name.lowercase() },
                )
        }

        private fun parseTime(s: String): Pair<Int, Int> {
            val parts = s.split(":")
            require(parts.size == 2) { "--time must be HH:MM" }
            val h = parts[0].toIntOrNull()?.takeIf { it in 0..23 }
                ?: throw IllegalArgumentException("bad hour in --time")
            val m = parts[1].toIntOrNull()?.takeIf { it in 0..59 }
                ?: throw IllegalArgumentException("bad minute in --time")
            return h to m
        }

        private fun parseRepeat(s: String?): ScheduledRepeatMode = when (s?.lowercase()) {
            null, "once" -> ScheduledRepeatMode.ONCE
            "daily" -> ScheduledRepeatMode.DAILY
            "weekdays" -> ScheduledRepeatMode.WEEKDAYS
            "custom" -> ScheduledRepeatMode.CUSTOM
            else -> throw IllegalArgumentException("--repeat must be once|daily|weekdays|custom")
        }

        private fun parseDays(s: String): Set<Int> {
            val map = mapOf(
                "sun" to Calendar.SUNDAY, "mon" to Calendar.MONDAY, "tue" to Calendar.TUESDAY,
                "wed" to Calendar.WEDNESDAY, "thu" to Calendar.THURSDAY, "fri" to Calendar.FRIDAY,
                "sat" to Calendar.SATURDAY,
            )
            return s.split(",").mapNotNull { map[it.trim().lowercase().take(3)] }.toSet()
        }

        /**
         * [T-scheduled-tool-prefill] Prefilled-command flags, named as on iOS
         * (ScheduledOffload.m / ScheduledPresetToolCall.fromCLI) so one
         * instruction works on both platforms:
         *
         *   --shell "<cmd>"            alias --command
         *   --shell-timeout <dur>      alias --command-timeout; 90 / 90s / 2m / 1h,
         *                              1s..1h (the shell tool's own ceiling)
         *   --tool <name> --tool-args '<json>'   the general form; only
         *                              shell_execute (alias shell/sh/bash) today,
         *                              args limited to command / timeout / tool_title
         *
         * The general form exists so another tool can be enabled later by adding
         * it to [PrefilledToolCall.SUPPORTED_TOOLS] without a new flag.
         */
        internal fun parsePrefill(args: OffloadArgs, label: String): PrefilledToolCall? {
            val names = listOf("shell", "command", "shell-timeout", "command-timeout", "tool", "tool-args")
            // A value-less flag (or one whose value starts with '-') parses as
            // a bare flag, which would silently create a task with no prefill.
            for (name in names) {
                if (args.hasFlag(name)) {
                    throw IllegalArgumentException("--$name needs a value (write --$name=<value> if it starts with '-')")
                }
            }
            val command = args.get("shell", "command")
            val timeoutRaw = args.get("shell-timeout", "command-timeout")
            val tool = args.get("tool")
            val toolArgs = args.get("tool-args")
            if (command == null && timeoutRaw == null && tool == null && toolArgs == null) return null
            if (command != null && toolArgs != null) {
                throw IllegalArgumentException("use either --command or --tool/--tool-args, not both")
            }
            val toolName = tool?.let { PrefilledToolCall.canonicalToolName(it) } ?: PrefilledToolCall.SHELL_TOOL
            if (toolName !in PrefilledToolCall.SUPPORTED_TOOLS) {
                throw IllegalArgumentException(
                    "--tool $tool is not supported as a prefilled tool yet; only shell_execute (alias: shell) is",
                )
            }
            var timeoutSec: Int? = timeoutRaw?.let {
                parseDurationSec(it) ?: throw IllegalArgumentException("--command-timeout must be a duration like 90s, 2m, 1h")
            }
            var cmd = command
            var title: String? = null
            if (toolArgs != null) {
                val obj = try {
                    JSONObject(toolArgs)
                } catch (e: Exception) {
                    throw IllegalArgumentException("--tool-args must be a JSON object, e.g. '{\"command\":\"date\"}'")
                }
                val unknown = obj.keys().asSequence().toSet() - setOf("command", "timeout", "tool_title")
                if (unknown.isNotEmpty()) {
                    throw IllegalArgumentException(
                        "--tool-args: unsupported key(s) ${unknown.sorted().joinToString()} for shell_execute (allowed: command, timeout)",
                    )
                }
                cmd = obj.opt("command") as? String
                    ?: throw IllegalArgumentException("--tool-args needs a \"command\" string")
                if (obj.has("timeout")) {
                    val t = obj.opt("timeout") as? Number
                        ?: throw IllegalArgumentException("--tool-args \"timeout\" must be a number of seconds")
                    // [T-android-scheduled-duration-finite] Through a Double
                    // and saturated: Number.toInt() on a Long wraps, so
                    // {"timeout": 4294967356} (2^32 + 60) came out as 60 and
                    // passed the 1..3600 check below.
                    if (timeoutSec == null) timeoutSec = saturatingSeconds(t.toDouble())
                }
                title = obj.optString("tool_title", "").ifBlank { null }
            }
            if (cmd.isNullOrBlank()) throw IllegalArgumentException("--command needs a shell command")
            val t = timeoutSec
            if (t != null && t !in PrefilledToolCall.TIMEOUT_RANGE_SEC) {
                throw IllegalArgumentException("--command-timeout must be between 1s and 1h")
            }
            val call = PrefilledToolCall.shell(cmd, title = title ?: label.ifBlank { null }, timeoutSec = t)
            call.validationError()?.let { throw IllegalArgumentException(it) }
            return call
        }

        /** `90`, `90s`, `2m`, `1h` → seconds; null when unparseable. */
        internal fun parseDurationSec(raw: String): Int? {
            val m = Regex("""^\s*(\d+(?:\.\d+)?)\s*([smh]?)\s*$""").find(raw.lowercase()) ?: return null
            val n = m.groupValues[1].toDoubleOrNull() ?: return null
            val mult = when (m.groupValues[2]) { "m" -> 60.0; "h" -> 3600.0; else -> 1.0 }
            return saturatingSeconds(n * mult)
        }

        /**
         * [T-android-scheduled-duration-finite] Seconds as an Int that never
         * wraps: rounded, then clamped to the Int range, with NaN / ±Inf mapped
         * outside any valid range. Port of iOS 40d74b5df's rule (reject
         * inf / nan / 1e20 before any Int conversion). `Math.round(x).toInt()`
         * truncated the Long, so `--shell-timeout 4294967356` (2^32 + 60)
         * became 60 and was accepted; now it saturates and the 1s..1h range
         * check rejects it.
         */
        internal fun saturatingSeconds(value: Double): Int = when {
            value.isNaN() -> Int.MIN_VALUE
            value >= Int.MAX_VALUE.toDouble() -> Int.MAX_VALUE
            value <= Int.MIN_VALUE.toDouble() -> Int.MIN_VALUE
            else -> Math.round(value).toInt()
        }

        private val HELP = """
            minis-scheduled — manage timed AI tasks (the same tasks as Settings › Scheduled Tasks).

            (no subcommand)  Same as `list`
            list
            create --prompt "..." | --prompt-file <path>  [--label L]  plus ONE trigger:
                   --after 30m                               once, after a delay (90s, 30m, 2h)
                   --interval 10m [--count N]                every interval (>= 60s), N times (default: until deleted)
                   --time HH:MM [--repeat once|daily|weekdays|custom --days mon,tue,...]
                                                             at a time of day (default once)
                   --trigger on-completion --of <taskId|jobId>
                                                             once, when that task or agent job finishes;
                                                             a task finishes when its schedule is over
                                                             (its one fire, or its last --count fire;
                                                             a daily task or endless --interval never);
                                                             {{result}} in --prompt becomes its result
                   [--trigger once|loop|cron|on-completion]  optional; inferred from the flags above
                   [--target follow-up|new|rerun --session <id> --message <id>]
                   [--model entry:<id>|group:<id or name>|<group name>|<modelId>]
                   [--thinking off|low|medium|high|xhigh|max|ultra]
                   [--start YYYY-MM-DD] [--end YYYY-MM-DD] [--disabled]
                   [--command "<shell command>" [--command-timeout 2m]]   prefilled first step
                   [--tool shell_execute --tool-args '{"command":"..."}']
            delete  --id <taskId>
            enable  --id <taskId>          re-enabling an --after/--interval task starts it over
            disable --id <taskId>
            run     --id <taskId>          fire immediately, off-schedule (not counted by --count)
            result  --id <taskId|label>    the latest fire, without waiting: JSON {id, label, status,
                                           sessionId, firedAt, finishedAt, text}; status is
                                           not_fired | running | done | failed (+ error) | disabled

            TARGET (default: follow-up when run inside a chat, new otherwise):
              follow-up  each fire is a new turn IN THIS CHAT (or in --session <id>); the
                         result comes back to the conversation that created the task
              new        each fire opens a separate new chat "Scheduled · <label>"; the
                         result does NOT appear in this conversation — only when the user
                         asks for that
              rerun      re-run a chat (--session, default: THIS chat) from a chosen user
                         message (--message, prompt ignored). --message is the message_id of a
                         role=user message from `minis-sessions-cli messages --id <session_id>`;
                         it is checked when the task is created. A chat other than this one
                         shows no badge in the chat list for the task.

            MODEL (--model, --target new only): entry:<id> or a bare entry id pins that exact
              entry, group:<id> a model group (the forms `minis-config get session.primaryModel`
              prints; ids from `minis-config get models`). A group can also be named:
              --model "Light Models" or group:"light models" (letter case ignored; ids and
              names from `minis-config get groups`). A bare model id is accepted only
              when one visible entry serves it; otherwise create fails and lists the entry ids.

            PROMPT FILE (--prompt-file <path>, instead of --prompt): a UTF-8 text file in the
              Linux file system, up to 64 KB, read ONCE when the task is created and stored as
              its prompt; editing the file later does not change the task. Handy for long or
              multi-line prompts that are awkward to quote.

            OUTPUT: `create` answers with a `delivery` line saying where every fire will
            land (this chat, another chat, a new chat, a rerun). Check it; if it is not
            what the user asked for, `delete --id` and create again with the right --target.
            For follow-up and rerun it also gives `sessionId`, the chat the fires land in;
            `--target new` makes its chat when it fires, so take it from `result` then.

            RESULT (result --id <taskId|label>): answers at once, never waits for a fire.
              status   not_fired  no fire yet
                       running    the latest fire's turn has not ended (sessionId, firedAt)
                       done       it ended; text = that fire's full final answer (its last
                                  reply after any tool calls), read from the chat
                       failed     timeout / rejected / an error, in `error`; `interrupted`
                                  when the app stopped before the fire ended
                       disabled   the task is disabled and never fired (a disabled task
                                  that has a result reports it, with "disabled": true)
              text is capped at 256 KB ("truncated": true). firedAt / finishedAt are epoch ms.
              --target new: sessionId is the chat that fire created. `list` shows the same
              status as lastRunStatus, plus lastFinishedAt; lastResultPreview stays a
              200-character preview. The whole conversation:
              `minis-sessions-cli messages --id <sessionId> --full`.

            PREFILLED TOOL CALL (--command, alias --shell):
              The shell command runs as the FIRST step of every fire, before the model is
              asked anything; the model receives its real output as an already-completed
              tool call and only has to act on it — one model request per fire instead of
              two. Use it when the command is the same every time (fetch a page, check a
              status, run a script). --command-timeout (alias --shell-timeout) takes 90s,
              2m, 1h (1s..1h; default 15m). --tool/--tool-args is the general form; only
              shell_execute is supported today (args: command, timeout).
              A failing command is not a failed task: the model sees its output and exit
              status and decides what to do (explain, retry, or report).

            Tasks are kept by the system alarm service: they fire even when Minis is in the
            background or closed, and survive a reboot (a force-stop pauses them until the
            app is next opened).

            EXAMPLES:
              minis-scheduled create --prompt "Remind me to drink water" --after 30m
              minis-scheduled create --prompt "Check the build status" --interval 10m --count 6 --label build-watch
              minis-scheduled create --time 08:00 --repeat daily --label Weather \
                --command "curl -s 'wttr.in/Shanghai?format=3'" \
                --prompt "Summarise today's weather and say whether I need an umbrella."
              minis-scheduled create --trigger on-completion --of build-watch \
                --prompt "The build watch ended with: {{result}}. Tell me if anything failed."
              minis-scheduled create --after 1m --target new --label digest --prompt-file /root/digest.txt
              minis-scheduled result --id digest     # poll until status is done or failed
        """.trimIndent()
    }
}
