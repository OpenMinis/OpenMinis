package com.openminis.app.sandbox.offload

import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.logging.AppLogger
import com.openminis.app.sandbox.NativeOffloadHandler
import com.openminis.app.sandbox.NativeOffloadRequest
import com.openminis.app.sandbox.NativeOffloadResult
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/**
 * T188 — `minis-sessions-cli` offload handler. Lets the in-shell agent
 * query historical chat sessions and messages without round-tripping
 * back through the LLM. Four subcommands:
 *
 *   list       List recent sessions, optionally filtered by id, keyword,
 *              and date range. Default if no subcommand is given.
 *   search     Search message content across sessions; --keywords
 *              required.
 *   messages   Read a paginated transcript of one session; --id required.
 *   status     [T-subagent-termination] Current state of one session; --id
 *              required. Same fields as iOS `status`, including how a sub
 *              agent run ended (termination_reason, last_tool_status, …).
 *   update     [T-sessions-cli-update] Change a session's title, group and/or
 *              icon ([FEAT-261113-06] or re-classify the icon, --icon-auto) through the same repository calls the session list's
 *              Edit sheet and group menu use (the UI refreshes from Room).
 *   groups     [T-sessions-cli-update] Every group with its session count.
 *   retry      [FIX-261130-02] Re-run a session from one of its user messages
 *              (`--session` required, as on iOS; `--message` = a message_id
 *              from `messages`, default the last user message).
 *   files      [FEAT-261124-05] ls / cat / cp / stat on another session's
 *              workspace, attachments, offloads and browser folders
 *              ([SessionFilesAccess]); the target session is only read.
 *
 * Mirrors iOS canonical CLI surface: argv shape, JSON envelope, exit
 * codes, error messages all line up. The on-device db (Room) is the
 * same shape as iOS (sqlite tables `sessions`/`messages` with matching
 * column names), so query semantics translate one-to-one.
 *
 * Output flags `--compact` / `-q` / `--quiet` are honored uniformly via
 * [OffloadOutput.formatBody], same as every other android-* / minis-*
 * tool.
 */
internal class SessionsOffloadHandler(
    private val repo: ChatRepository,
    /** The authoritative is-running signal (iOS: SessionActivityTracker.isActive). */
    private val isRunning: (String) -> Boolean = { com.openminis.app.service.SessionActivityTracker.isActive(it) },
    /** A live sub agent job still runs in this session (registry), for `interrupted` resolution. */
    private val hasLiveJob: (String) -> Boolean = { sid ->
        com.openminis.app.agent.jobs.AgentJobRegistry.list().any { it.runSessionId == sid && it.isActive }
    },
    /**
     * [T-sessions-cli-update] `update --title-auto`: the session list's
     * Regenerate Title (SessionTitleRegenerator); true when a title was written.
     */
    private val titleRegenerator: (suspend (String) -> Boolean)? = null,
    /**
     * [FEAT-261113-06] `update --icon-auto`: the list's Regenerate Icon
     * (SessionTitleRegenerator.reclassifyIcon). Throws when no model answered.
     */
    private val iconReclassifier: (suspend (String) -> com.openminis.app.ui.sessions.IconAutoOutcome)? = null,
    /**
     * [FEAT-261124-05] `files`: the app's files dir, holding
     * `minis-sessions/<id>/{workspace,attachments,offloads,browser}` and
     * `minis-global/`. Null (tests of the other commands): `files` finds no session.
     */
    private val filesDir: java.io.File? = null,
    /** [FEAT-261124-05] Writable external mounts as (guest path, host path). */
    private val writableMounts: () -> List<Pair<String, String>> = ::defaultWritableMounts,
    /** [FEAT-261124-05] The chat whose /var/minis the calling shell has mounted (a sub agent: its parent). */
    private val mountedSessionFor: (String?) -> String? = { OffloadCallerSession.resolve(it).sid },
    /** [FEAT-261125-42] `send`: new chats and the prompt channel. Null: `send` answers `unavailable`. */
    private val sendPort: SessionsSendPort? = null,
    /**
     * [FIX-261130-04] A sub agent of this chat is still working. `retry` of
     * such a parent would rewind the chat its results are about to land in;
     * [isRunning] only reflects the chat's own loop.
     */
    private val hasChildWork: (String) -> Boolean = { sid ->
        com.openminis.app.agent.jobs.AgentJobRegistry.list().any { it.isActive && it.target.parentSessionIdOrNull == sid }
    },
) : NativeOffloadHandler {

    override fun handle(request: NativeOffloadRequest): NativeOffloadResult {
        // argv[0] is the program name ("minis-sessions-cli"); subcommand
        // and options follow. Drop argv[0] before parsing so positional[0]
        // is the subcommand name. `full` is declared boolean so
        // `--full <token>` never greedily consumes the next token as a value
        // (e.g. `--full` placed before the subcommand). Same for `--tools`.
        val args = OffloadArgs(request.argv.drop(1), booleanFlags = setOf("full", "tools", "title-auto", "icon-auto"))
        if (args.hasFlag("h", "help")) {
            return NativeOffloadResult(0, OffloadOutput.formatBody(HELP_TEXT, args) + "\n")
        }

        // [FEAT-261124-05] `files` parses its own argv (see [cmdFiles]).
        if (filesSubcommand(request.argv.drop(1))) return cmdFiles(request, args)

        val sub = args.positional.firstOrNull() ?: "list"
        val caller = { callerSession(request.sessionId) }
        return try {
            when (sub) {
                // `-m <model>`: the parser reads a single-dash option as a bare
                // flag, so the alias is spelled out before `send` parses.
                "send" -> cmdSend(
                    OffloadArgs(request.argv.drop(1).map { if (it == "-m") "--model" else it }),
                )
                "list" -> cmdList(args)
                "search" -> cmdSearch(args)
                "messages" -> cmdMessages(args, caller)
                "status" -> cmdStatus(args, caller)
                "update" -> cmdUpdate(args, caller)
                "groups" -> cmdGroups(args)
                "retry" -> cmdRetry(args, request.sessionId)
                else -> {
                    val err = errorEnvelope(
                        sub,
                        "INVALID_ARGS",
                        "Unknown command '$sub'. Valid: list, search, messages, send, retry, status, update, groups, files. " +
                            "Use --help for details.",
                    )
                    NativeOffloadResult(
                        EXIT_INVALID_ARGS,
                        OffloadOutput.formatBody(err.toString(2), args) + "\n" + HELP_TEXT,
                    )
                }
            }
        } catch (e: Throwable) {
            // Last-ditch: any unexpected exception (sql parse error, OOM,
            // …) becomes an INTERNAL envelope rather than a crash so the
            // shell stays alive and the agent can read the failure.
            AppLogger.warning(TAG, "uncaught: ${e.message}")
            val err = errorEnvelope(sub, "INTERNAL", e.message ?: "unknown error")
            NativeOffloadResult(
                1,
                OffloadOutput.formatBody(err.toString(2), args) + "\n",
            )
        }
    }

    private fun cmdList(args: OffloadArgs): NativeOffloadResult {
        val ids = parseIds(args)
        val kws = parseKeywords(args)
        val startMs = parseDate(args.get("start"))
        val endMs = parseEndDate(args.get("end"))
        val limit = parseLimit(args)
        // [T-sessions-cli-update] --group <name>: exact, case-sensitive name
        // (every group with that name - names are not unique); "" = ungrouped.
        val groupFilter = args.get("group")?.let(SessionsUpdateRules::normalizedGroup)

        val (metas, folderNames) = runBlocking {
            val folders = repo.listFolders()
            val folderIds = groupFilter?.let { g ->
                if (g.isEmpty()) emptyList() else folders.filter { SessionsUpdateRules.groupNameMatches(it.name, g) }.map { it.id }
            }
            val rows = if (folderIds != null && groupFilter!!.isNotEmpty() && folderIds.isEmpty()) emptyList()
            else repo.querySessionsMeta(ids, kws, limit, startMs, endMs, folderIds)
            rows to folders.associate { it.id to it.name }
        }

        val sessions = JSONArray()
        for (m in metas) {
            val s = JSONObject()
                .put("session_id", m.id)
                .put("started_at", DATE_FMT.format(Date(m.startedAt)))
                .put("last_active", DATE_FMT.format(Date(m.lastActive)))
                .put("message_count", m.messageCount)
            // Optional fields — only emit when non-null so the JSON
            // matches iOS's `(optional)` shape rather than carrying
            // null literals through to the agent prompt.
            // [T-sessions-cli-update] title / group / icon are always present
            // ("" = untitled / ungrouped / default icon).
            s.put("title", m.title.orEmpty())
            s.put("group", m.folderId?.let { folderNames[it] }.orEmpty())
            s.put("icon", m.category.orEmpty())
            m.preview?.let { if (it.isNotBlank()) s.put("preview", it) }
            m.source?.let { if (it.isNotBlank()) s.put("source", it) }
            sessions.put(s)
        }
        val data = JSONObject()
            .put("count", sessions.length())
            .put("sessions", sessions)
        return emit("list", data, args)
    }

    private fun cmdSearch(args: OffloadArgs): NativeOffloadResult {
        val kws = parseKeywords(args).orEmpty()
        if (kws.isEmpty()) {
            val err = errorEnvelope(
                "search",
                "INVALID_ARGS",
                "--keywords is required for search. " +
                    "Example: minis-sessions-cli search --keywords \"API error\"",
            )
            return NativeOffloadResult(
                EXIT_INVALID_ARGS,
                OffloadOutput.formatBody(err.toString(2), args) + "\n" + HELP_TEXT,
            )
        }
        val ids = parseIds(args)
        val startMs = parseDate(args.get("start"))
        val endMs = parseEndDate(args.get("end"))
        val limit = parseLimit(args)

        val matches = runBlocking { repo.searchMessages(ids, kws, limit, startMs, endMs) }

        val msgs = JSONArray()
        for (m in matches) {
            msgs.put(
                JSONObject()
                    .put("session_id", m.sessionId)
                    .put("message_id", m.messageId)
                    .put("role", m.role)
                    .put("created_at", DATE_FMT.format(Date(m.createdAt)))
                    .put("snippet", m.snippet),
            )
        }
        val data = JSONObject()
            .put("count", msgs.length())
            .put("messages", msgs)
        return emit("search", data, args)
    }

    /**
     * [PAR-261111-04] Shared spec sessions-update.md §5: the chat that ran the
     * command, or null. Only the dispatch id of the agent shell
     * (MINIS_CHAT_SESSION_ID) counts, and only when it names a stored chat -
     * never "the most recently active chat". The interactive terminal exports
     * no id, so a command typed there has no caller. The raw dispatch id, not
     * [OffloadCallerSession]'s mounted parent: a sub agent defaulting to its
     * own hidden session gets not_allowed (§5.3 rule 4), never its parent.
     */
    private fun callerSession(dispatchSid: String?): String? {
        val sid = dispatchSid?.trim()?.takeIf { it.isNotEmpty() && it != "terminal" } ?: return null
        return sid.takeIf { runBlocking { repo.getSession(it) } != null }
    }

    /**
     * §5.3: an id given (even an empty one) is used as before, with its old
     * error; only an ABSENT id option falls back to the calling chat. Returns
     * the id (null = none) and its `id_source`.
     */
    private fun pickId(args: OffloadArgs, caller: () -> String?, positional: String? = null): Pair<String?, String> {
        // Present = with a value ([OffloadArgs.get]) or bare ([OffloadArgs.hasFlag], no value).
        if (args.get("id") != null || args.hasFlag("id")) return args.get("id")?.trim()?.takeIf { it.isNotEmpty() } to ID_EXPLICIT
        if (positional != null) return positional.trim().takeIf { it.isNotEmpty() } to ID_EXPLICIT
        val sid = caller() ?: return null to ID_NONE
        return sid to ID_CURRENT
    }

    private fun cmdMessages(args: OffloadArgs, caller: () -> String?): NativeOffloadResult {
        val (picked, idSource) = pickId(args, caller)
        val sessionId = picked
            ?: run {
                val err = errorEnvelope(
                    "messages",
                    "INVALID_ARGS",
                    if (idSource == ID_NONE) NO_CURRENT_SESSION
                    else "--id <session_id> is required. Use 'list' first to find session IDs.",
                )
                return NativeOffloadResult(
                    EXIT_INVALID_ARGS,
                    OffloadOutput.formatBody(err.toString(2), args) + "\n" + HELP_TEXT,
                )
            }
        val limit = parseLimit(args)
        val offset = (args.getInt("offset") ?: 0).coerceAtLeast(0)
        // [T-android-sessions-cli-full] --full lifts the per-message text cap
        // from the default 600 to 50000 chars (iOS parity). Previously the flag
        // was silently ignored — every message stayed truncated at 600 no
        // matter what the caller passed, gutting transcript exports.
        val full = args.hasFlag("full")
        val maxChars = if (full) ChatRepository.MESSAGE_TEXT_MAX_FULL else ChatRepository.MESSAGE_TEXT_MAX
        // [T-android-sessions-cli-messages-daterange] GH#200 (iOS 8f3189a73).
        // HELP_TEXT documents --start / --end and `list` / `search` honour
        // them, but `messages` parsed neither — the CLI accepted the flags and
        // silently returned the whole session, which reads as the filter
        // working and matching everything.
        val startMs = parseDate(args.get("start"))
        val endMs = parseEndDate(args.get("end"))
        // [T-android-sessions-cli-tool-calls] Opt-in, so the default output is
        // unchanged (iOS 7af22b59f).
        val tools = args.hasFlag("tools")

        val (page, total) = runBlocking {
            // Single coroutine block so the two reads see a consistent
            // snapshot — ordering matters less than ensuring we don't
            // surface a `total` that disagrees with the slice we
            // returned (e.g. another session interleaving inserts mid-
            // call). Room serializes via the suspending dispatcher so
            // these run sequentially in the same coroutine.
            // Both reads take the SAME date range on purpose: an unfiltered
            // count next to a filtered page would make `total` describe the
            // whole session while the slice covers only the matches, so
            // `hasMore` would lie. iOS 8f3189a73 calls this out explicitly.
            repo.loadMessagePage(sessionId, offset, limit, maxChars, startMs, endMs, includeTools = tools) to
                repo.messageCountInRange(sessionId, startMs, endMs)
        }

        val msgs = JSONArray()
        for (m in page) {
            val obj = JSONObject()
                .put("message_id", m.messageId)
                .put("role", m.role)
                .put("created_at", DATE_FMT.format(Date(m.createdAt)))
                .put("text", m.text)
            // Only present when the stored text exceeded the cap, so normal
            // messages serialize byte-identically to before (iOS parity).
            if (m.truncated) obj.put("truncated", true)
            if (tools) {
                obj.put("tool_calls", toolCallsJson(m.toolUses, maxChars))
                obj.put("tool_results", toolResultsJson(m.toolResults, maxChars))
            }
            msgs.put(obj)
        }
        val data = JSONObject()
            .put("session_id", sessionId)
            .put("id_source", idSource)
            .put("offset", offset)
            .put("limit", limit)
            .put("full", full)
            .put("max_chars", maxChars)
            .put("total", total)
            .put("count", msgs.length())
            .put("messages", msgs)
        // Only when on, so the default envelope keeps exactly its old keys.
        if (tools) data.put("tools", true)
        return emit("messages", data, args)
    }

    /**
     * [T-subagent-termination] `status --id <session_id>`: is it running, what
     * did it last say and do, and — for a sub agent session — how did its run
     * end. Port of iOS `getSessionStatus` with its 2026-10-04 fixes:
     * last_message / last_tool come from the stored transcript (iOS returned ""
     * for any session whose view model was not cached), and the termination
     * record is merged in. A record still `running` with nothing alive behind
     * it is reported (and stored) as `interrupted`.
     */
    private fun cmdStatus(args: OffloadArgs, caller: () -> String?): NativeOffloadResult {
        val (picked, idSource) = pickId(args, caller, positional = args.positional.getOrNull(1))
        val sessionId = picked
            ?: run {
                val err = errorEnvelope("status", "INVALID_ARGS",
                    if (idSource == ID_NONE) NO_CURRENT_SESSION else "--id <session_id> is required for status.")
                return NativeOffloadResult(
                    EXIT_INVALID_ARGS,
                    OffloadOutput.formatBody(err.toString(2), args) + "\n" + HELP_TEXT,
                )
            }
        val (session, rows) = runBlocking { repo.getSession(sessionId) to repo.loadMessages(sessionId) }
        if (session == null) {
            val err = errorEnvelope("status", "session_not_found", "No session with id $sessionId.")
            err.getJSONObject("data").put("session_id", sessionId)
            return NativeOffloadResult(1, OffloadOutput.formatBody(err.toString(2), args) + "\n")
        }
        val running = isRunning(sessionId)
        val termination = com.openminis.app.agent.jobs.SubAgentTerminationStore.shared
            .resolved(sessionId, isLive = running || hasLiveJob(sessionId))
        val group = runBlocking { session.folderId?.let { repo.getFolder(it)?.name } }.orEmpty()
        return emit("status", statusData(session, rows, running, termination, group).put("id_source", idSource), args)
    }

    /**
     * [T-sessions-cli-update] `update --id <id> [--title t | --title-auto] [--group g] [--icon i]`.
     * Same contract and order of steps as iOS SessionsOffloadBridge.updateSession:
     *
     *  1. Argument errors ([SessionsUpdateRules.validate]) before any lookup.
     *  2. session_not_found / not_allowed (a sub agent's hidden session).
     *  3. --title-auto first, through the list's own Regenerate Title
     *     ([titleRegenerator]); if it fails nothing else is written.
     *  4. Title / icon in one write - the Edit sheet's own repository call -
     *     skipped when nothing differs, so a no-op does not re-sort the list.
     *  5. Group: exact (trimmed) name, created when missing, "" ungroups -
     *     the group picker's createFolder / setFolderForSessions.
     *  6. `changed`: the fields whose value differs, in the order title, group, icon.
     *
     * Every write goes through ChatRepository, so the list and an open chat
     * refresh from Room as after an edit in the app.
     */
    private fun cmdUpdate(args: OffloadArgs, caller: () -> String?): NativeOffloadResult {
        for (f in listOf("id", "title", "group", "icon")) {
            if (args.hasFlag(f) && args.get(f) == null) return updateFail(args, SessionsUpdateRules.INVALID_ARGUMENTS, "--$f needs a value.")
        }
        val (picked, idSource) = pickId(args, caller)
        val id = picked
            ?: return updateFail(args, SessionsUpdateRules.INVALID_ARGUMENTS,
                if (idSource == ID_NONE) NO_CURRENT_SESSION
                else "--id <session_id> is required for update. Use 'list' first to find a session ID.")
        val req = SessionsUpdateRules.Request(
            title = args.get("title"),
            titleAuto = args.hasFlag("title-auto"),
            group = args.get("group"),
            icon = args.get("icon"),
            iconAuto = args.hasFlag("icon-auto"),
        )
        SessionsUpdateRules.validate(req)?.let { return updateFail(args, it.code, it.message) }

        val outcome = runBlocking { performUpdate(id, req) }
        return when (outcome) {
            is SessionsUpdateRules.Outcome.Failed -> updateFail(args, outcome.code, outcome.message)
            is SessionsUpdateRules.Outcome.Done -> {
                AppLogger.info(TAG, "[SessionsCLI] update ${id.take(8)} changed=${outcome.changed} iconAuto=${outcome.iconAuto ?: "-"}")
                val data = JSONObject()
                    .put("id", id)
                    .put("title", outcome.after.title)
                    .put("group", outcome.after.group)
                    .put("icon", outcome.after.icon)
                    .put("changed", JSONArray(outcome.changed))
                    .put("id_source", idSource)
                // Only when --icon-auto ran, so every other update keeps its keys.
                outcome.iconAuto?.let { data.put("icon_auto", it) }
                emit("update", data, args, timestamp = true)
            }
        }
    }

    private suspend fun snapshot(session: com.openminis.app.data.db.ChatSessionEntity) = SessionsUpdateRules.Snapshot(
        title = session.title.orEmpty(),
        group = session.folderId?.let { repo.getFolder(it)?.name }.orEmpty(),
        icon = session.category.orEmpty(),
    )

    private suspend fun performUpdate(id: String, req: SessionsUpdateRules.Request): SessionsUpdateRules.Outcome {
        val fail = SessionsUpdateRules.Outcome::Failed
        val session = repo.getSession(id)
            ?: return fail(SessionsUpdateRules.SESSION_NOT_FOUND, "No session with id $id.")
        if (session.isChild) {
            return fail(SessionsUpdateRules.NOT_ALLOWED,
                "$id is a sub agent's hidden session; edit its parent ${session.parentSessionId.orEmpty()} instead.")
        }
        val before = snapshot(session)

        // 1. --title-auto first: on failure nothing else has been written.
        if (req.titleAuto) {
            val regen = titleRegenerator
                ?: return fail(SessionsUpdateRules.TITLE_AUTO_FAILED, "Title regeneration is not available.")
            val ok = runCatching { kotlinx.coroutines.withTimeoutOrNull(TITLE_AUTO_TIMEOUT_MS) { regen(id) } }.getOrElse {
                return fail(SessionsUpdateRules.TITLE_AUTO_FAILED, it.message ?: it.javaClass.simpleName)
            } ?: return fail(SessionsUpdateRules.TITLE_AUTO_FAILED, "Title regeneration timed out after ${TITLE_AUTO_TIMEOUT_MS / 1000} s.")
            if (!ok || repo.getSession(id)?.title.isNullOrBlank()) {
                return fail(SessionsUpdateRules.TITLE_AUTO_FAILED,
                    "No title was generated: the session needs at least one user message and one reply.")
            }
        }

        // 2. Title / icon: one write, skipped when nothing differs.
        if (req.title != null || req.icon != null) {
            val current = repo.getSession(id) ?: return fail(SessionsUpdateRules.SESSION_NOT_FOUND, "Session $id was deleted during the update.")
            val newTitle = req.title?.let(SessionsUpdateRules::normalizedTitle) ?: current.title
            val newCategory = if (req.icon != null) SessionsUpdateRules.normalizedIcon(req.icon)!!.ifEmpty { null } else current.category
            if (newTitle != current.title || newCategory != current.category) {
                // [FEAT-261113-06] The user's save, as the Edit sheet's: a
                // changed icon is recorded as their choice, "" hands the
                // session back to automatic, a title alone changes neither.
                if (newTitle != null) repo.saveSessionTitleAndIcon(id, newTitle, newCategory)
                else repo.saveSessionIcon(id, newCategory)
            }
        }

        // 3. Group: exact name, created when missing, "" ungroups.
        if (req.group != null) {
            val name = SessionsUpdateRules.normalizedGroup(req.group)
            val folderId = if (name.isEmpty()) null else {
                val folders = repo.listFolders()
                val matches = folders.filter { SessionsUpdateRules.groupNameMatches(it.name, name) }
                val activity = if (matches.size > 1) matches.associate { f ->
                    f.id to repo.sessionIdsInFolder(f.id).mapNotNull { repo.getSession(it)?.updatedAt }.maxOrNull()
                } else emptyMap()
                SessionsUpdateRules.pickFolder(name, folders.map { SessionsUpdateRules.FolderRef(it.id, it.name, it.createdAt) }, activity)
                    ?: repo.createFolder(name).id.also { AppLogger.info(TAG, "[SessionsCLI] update ${id.take(8)} created group") }
            }
            val current = repo.getSession(id)
            if (current != null && current.folderId != folderId) repo.setFolderForSessions(folderId, listOf(id))
        }

        // 4. [FEAT-261113-06] --icon-auto last, so the model sees the group
        //    the session was just moved into. The title is not touched; an
        //    icon the user picked is kept and reported as such, not an error.
        var iconAuto: String? = null
        if (req.iconAuto) {
            val reclassify = iconReclassifier
                ?: return fail(SessionsUpdateRules.ICON_AUTO_FAILED, "Icon classification is not available.")
            val outcome = runCatching { kotlinx.coroutines.withTimeoutOrNull(TITLE_AUTO_TIMEOUT_MS) { reclassify(id) } }.getOrElse {
                return fail(SessionsUpdateRules.ICON_AUTO_FAILED, "Icon classification failed: ${it.message ?: it.javaClass.simpleName}")
            } ?: return fail(SessionsUpdateRules.ICON_AUTO_FAILED, "Icon classification timed out after ${TITLE_AUTO_TIMEOUT_MS / 1000} s.")
            iconAuto = outcome.wire
        }

        val final = repo.getSession(id) ?: return fail(SessionsUpdateRules.SESSION_NOT_FOUND, "Session $id was deleted during the update.")
        val after = snapshot(final)
        return SessionsUpdateRules.Outcome.Done(after, SessionsUpdateRules.changedFields(before, after), iconAuto)
    }

    /**
     * iOS's error envelope (noff_json_error): `{ok:false, tool, action,
     * error:{code, message}}`; `-q` prints just `error`. Usage errors
     * (invalid_arguments, invalid_icon) exit 2, errors about the session 1.
     */
    private fun updateFail(args: OffloadArgs, code: String, msg: String): NativeOffloadResult {
        val error = JSONObject().put("code", code).put("message", msg)
        // An extra key the shared spec allows: the keys an agent can retry with.
        if (code == SessionsUpdateRules.INVALID_ICON) error.put("valid_icons", JSONArray(SessionsUpdateRules.ICON_NAMES))
        val err = JSONObject()
            .put("ok", false)
            .put("tool", TOOL_NAME)
            .put("action", "update")
            .put("error", error)
            .put("timestamp", isoNow())
        val exit = if (code == SessionsUpdateRules.INVALID_ARGUMENTS || code == SessionsUpdateRules.INVALID_ICON) EXIT_INVALID_ARGS else 1
        return NativeOffloadResult(exit, OffloadOutput.formatBody(err.toString(2), args) + "\n")
    }

    /**
     * [FEAT-261125-42] `send "<prompt>" [--session <id>] [--model <spec>]`:
     * hand a prompt to a new chat, or to an existing one with --session, and
     * answer at once (iOS SessionsOffloadBridge.sendPrompt). `status` is what
     * the chat did with it: Running, or Queued behind the turn it is in.
     *
     * --model names what a NEW chat runs on - a model group by name (letter
     * case ignored) or id, `group:<id or name>`, `entry:<id>`, a bare entry id
     * or a model id one visible entry serves ([ScheduledModelSource.resolve],
     * shared with `minis-scheduled create --model`). A group binds the chat to
     * the group, so its fallback applies; an entry pins that one model. It is
     * resolved before the chat is created: a name that matches nothing leaves
     * no empty chat behind.
     */
    private fun cmdSend(args: OffloadArgs): NativeOffloadResult {
        for (f in listOf("model", "session", "prompt")) {
            if (args.hasFlag(f) && args.get(f) == null) return sendFail(args, "invalid_arguments", "--$f needs a value.")
        }
        val prompt = (args.positional.getOrNull(1) ?: args.get("prompt"))?.takeIf { it.isNotBlank() }
            ?: return sendFail(
                args, "invalid_arguments",
                "send requires a prompt argument. Example: minis-sessions-cli send \"hello\" --model \"Light Models\"",
            )
        val port = sendPort ?: return sendFail(args, "unavailable", "send is not available in this build.")
        val sessionArg = args.get("session")?.trim()
        val modelArg = args.get("model")
        if (sessionArg != null && modelArg != null) {
            return sendFail(
                args, "invalid_arguments",
                "--model only applies to a new chat; a follow-up (--session) keeps that chat's model.",
            )
        }
        val model = modelArg?.let { raw ->
            val (entries, groups) = port.models()
                ?: return sendFail(args, "model_settings_not_loaded", "--model: model settings are not loaded yet; try again.")
            try {
                com.openminis.app.scheduled.ScheduledModelSource.resolve(raw, entries, groups)
            } catch (e: IllegalArgumentException) {
                return sendFail(args, MODEL_NOT_FOUND, e.message ?: "--model: '$raw' matches no model group or model entry")
            }
        }
        return runBlocking {
            val isNew = sessionArg == null
            val (sid, modelName) = if (sessionArg != null) {
                val row = repo.getSession(sessionArg)
                    ?: return@runBlocking sendFail(args, "session_not_found", "No session with id '$sessionArg'. Use 'list' to find one.")
                row.id to row.modelId
            } else {
                val made = port.createSession(model)
                    ?: return@runBlocking sendFail(args, "session_unavailable", "No model was given with --model and no usable default model group is set, so a new chat cannot be started. Pass --model, or set a default model group in Settings.")
                made.id to made.modelName
            }
            val r = port.prompt(sid, prompt)
            val data = JSONObject()
                .put("session_id", sid)
                .put("is_new_session", isNew)
                .put("model_name", modelName)
            when (r.status) {
                "Running", "Queued" -> emit(
                    "send",
                    data.put("status", r.status)
                        .put("queued", r.status == "Queued")
                        .put("prompt", prompt)
                        .put("response_text", ""),
                    args,
                )
                "Rejected" -> sendFail(args, "send_rejected", r.responseText ?: "The chat did not take the prompt.", data)
                else -> sendFail(args, "send_failed", r.responseText ?: "The prompt could not be sent.", data)
            }
        }
    }

    /**
     * [FIX-261130-02] `retry --session <id> [--message <message_id>]`: re-run
     * that session from one of its user messages, like the bubble's Retry and
     * a scheduled `--target rerun` fire (HeadlessChatRunner.retry, by the
     * database message id that `messages` prints). Returns at once with
     * status "Retrying", as on iOS.
     *
     * `--session` never defaults to the chat running the command (iOS
     * SessionsDefaultSession leaves retry out on purpose): re-running that
     * chat would replace the very turn that is running this command. The
     * same session given explicitly is refused for the same reason, and so
     * is a session still running a turn (iOS waits up to 30 s for it; here
     * the caller is told to poll `status` and try again).
     */
    private fun cmdRetry(args: OffloadArgs, dispatchSid: String?): NativeOffloadResult {
        for (f in listOf("session", "message")) {
            if (args.hasFlag(f) && args.get(f) == null) return retryFail(args, "invalid_arguments", "--$f needs a value.")
        }
        val sid = args.get("session")?.trim()?.takeIf { it.isNotEmpty() }
            ?: return retryFail(
                args, "invalid_arguments",
                "retry needs --session <session_id> (it never defaults to the current chat). " +
                    "Use 'list' to find one, and 'messages --id <session_id>' for its message ids.",
            )
        val mid = args.get("message")?.trim()?.takeIf { it.isNotEmpty() }
        if (sid == callerSession(dispatchSid)) {
            return retryFail(
                args, "invalid_arguments",
                "retry cannot re-run the chat that is running this command: it would replace this very turn. " +
                    "To re-run this chat later, use `minis-scheduled create --target rerun --message <message_id> --after <delay>`.",
            )
        }
        return runBlocking {
            val row = repo.getSession(sid)
                ?: return@runBlocking retryFail(args, "session_not_found", "No session with id '$sid'. Use 'list' to find one.")
            val all = repo.dao.loadMessages(sid)
            val target = if (mid != null) {
                all.firstOrNull { it.id == mid }
                    ?: return@runBlocking retryFail(
                        args, "message_not_found",
                        "No message '$mid' in session $sid. Use the message_id of a role=user message from " +
                            "'messages --id $sid'.",
                    )
            } else {
                all.lastOrNull { it.role == "user" }
                    ?: return@runBlocking retryFail(args, "message_not_found", "Session $sid has no user message to retry.")
            }
            if (target.role != "user") {
                return@runBlocking retryFail(
                    args, RETRY_NOT_USER,
                    "Message '${target.id}' is a ${target.role} message; retry re-runs from a USER message. " +
                        "Use the message_id of a role=user message from 'messages --id $sid'.",
                )
            }
            // [FIX-261130-04] Image-only: the retry path re-runs a message's
            // text, so it would not start (the bubble's Retry does nothing
            // for one either). Say so instead of a retry that never runs.
            if (com.openminis.app.debug.HeadlessChatRunner.extractText(target.partsJson).isNullOrBlank()) {
                return@runBlocking retryFail(
                    args, RETRY_NO_TEXT,
                    "Message '${target.id}' has no text (attachments only), so it cannot be re-run. " +
                        "Use the message_id of a user message with text from 'messages --id $sid'.",
                )
            }
            if (isRunning(sid) || hasChildWork(sid)) {
                return@runBlocking retryFail(
                    args, RETRY_BUSY,
                    "Session $sid is still running a turn or a sub agent. Wait until 'status --id $sid' reports it idle, then retry.",
                )
            }
            val port = sendPort?.retry
                ?: return@runBlocking retryFail(args, "unavailable", "retry is not available in this build.")
            val r = port(sid, target.id)
            val data = JSONObject()
                .put("session_id", sid)
                .put("message_id", target.id)
                .put("model_name", row.modelId)
                .put("prompt", (com.openminis.app.debug.HeadlessChatRunner.extractText(target.partsJson) ?: "").take(100))
            data.put("deleted_message_count", r.deletedMessageCount)
            if (r.status == "Retrying" || r.status == "Completed") {
                emit("retry", data.put("status", "Retrying").put("response_text", ""), args)
            } else {
                // [FIX-261130-04] The chat names why it did not start (a code
                // from ChatViewModel.startRetryFromMessage); anything else is
                // retry_not_started, as on iOS.
                val code = r.responseText?.takeIf { it in RETRY_CODES } ?: RETRY_NOT_STARTED
                retryFail(args, code, retryExplanation(code, sid, r.responseText), data)
            }
        }
    }

    private fun retryExplanation(code: String, sid: String, raw: String?): String = when (code) {
        RETRY_BUSY -> "Session $sid is still running a turn. Wait until 'status --id $sid' reports it idle, then retry."
        RETRY_COMPACTED -> "That message is in the compacted part of the chat and can no longer be re-run; " +
            "pick a later user message from 'messages --id $sid'."
        RETRY_NOT_FOUND -> "No such message in session $sid; get ids with 'messages --id $sid'."
        RETRY_NOT_USER -> "Only a user message can be re-run; get ids with 'messages --id $sid'."
        RETRY_NO_TEXT -> "That message has no text (attachments only), so it cannot be re-run."
        "no_provider" -> "No model is configured for session $sid, so it cannot re-run."
        else -> "The session could not re-run now (${raw ?: "not started"}); try again shortly."
    }

    private fun retryFail(args: OffloadArgs, code: String, msg: String, data: JSONObject? = null): NativeOffloadResult {
        val err = JSONObject()
            .put("ok", false)
            .put("tool", TOOL_NAME)
            .put("action", "retry")
            .put("error", code)
            .put("message", msg)
        if (data != null) err.put("data", data)
        val exit = if (code == "invalid_arguments") EXIT_INVALID_ARGS else 1
        return NativeOffloadResult(exit, OffloadOutput.formatBody(err.toString(2), args) + "\n")
    }

    /**
     * `send` failed: `{"ok":false,"error":"<code>","message":"..."}` (plus the
     * tool / action keys, and `data` once a chat is known). Bad arguments exit 2.
     */
    private fun sendFail(args: OffloadArgs, code: String, msg: String, data: JSONObject? = null): NativeOffloadResult {
        val err = JSONObject()
            .put("ok", false)
            .put("tool", TOOL_NAME)
            .put("action", "send")
            .put("error", code)
            .put("message", msg)
        if (data != null) err.put("data", data)
        val exit = if (code == "invalid_arguments") EXIT_INVALID_ARGS else 1
        return NativeOffloadResult(exit, OffloadOutput.formatBody(err.toString(2), args) + "\n")
    }

    /**
     * [T-sessions-cli-update] `groups`: every group as `{name, session_count}`,
     * same-named groups separately. Order as the home list shows them:
     * pinned groups first, then groups by their newest member's activity,
     * then empty groups. `session_count` counts home-list sessions only (no
     * hidden child sessions).
     */
    private fun cmdGroups(args: OffloadArgs): NativeOffloadResult {
        val rows = runBlocking {
            repo.listFolders().map { f ->
                val members = repo.sessionIdsInFolder(f.id).mapNotNull { repo.getSession(it) }.filter { !it.isChild }
                Triple(f, members.size, members.maxOfOrNull { it.updatedAt })
            }
        }.sortedWith(
            compareByDescending<Triple<com.openminis.app.data.db.FolderEntity, Int, Long?>> { it.first.pinnedAt != null }
                .thenByDescending { it.first.pinnedAt ?: 0L }
                .thenByDescending { it.third != null }
                .thenByDescending { it.third ?: 0L },
        )
        val arr = JSONArray()
        for ((f, count, _) in rows) arr.put(JSONObject().put("name", f.name).put("session_count", count))
        return emit("groups", JSONObject().put("count", arr.length()).put("groups", arr), args, timestamp = true)
    }

    // ─── files ────────────────────────────────────────────────────────

    /**
     * [FEAT-261124-05] `files --id <sid> ls|cat|cp|stat ...`: read another
     * chat's per-session folders and copy out of them. The rules are
     * [SessionFilesAccess] (pure, unit-tested); this supplies the environment.
     *
     * Android specifics, compared with iOS:
     *  - PRoot hands the handler the argv as typed and the tracee's GUEST cwd
     *    ([NativeOffloadRequest.cwd]), so there is no host-to-guest mapping
     *    of arguments to undo.
     *  - A session's folders are `filesDir/minis-sessions/<id>/<root>`
     *    ([com.openminis.app.sandbox.SessionMounts]); the caller's writable
     *    folders are the same directories its shell has bind-mounted: its own
     *    four (a sub agent: its parent's), the global memory / skills /
     *    shared / mcp-servers, and external mounts that are writable.
     *    `/var/minis/docs` is read-only and never listed. The rest of the
     *    guest file system (/root, /tmp, ...) is not a destination, as on iOS.
     */
    private fun cmdFiles(request: NativeOffloadRequest, args: OffloadArgs): NativeOffloadResult {
        val parsed = parseFilesArgs(request.argv.drop(1))
        val sid = parsed.sessionId
        // A session id is one path component: anything else cannot name a
        // session directory, and is reported as not found.
        val plausible = sid.isNotEmpty() && '/' !in sid && sid != "." && sid != ".." && '\u0000' !in sid
        val base = filesDir
        val exists = base != null && plausible && runBlocking { repo.getSession(sid) } != null
        val known = if (exists) emptyList() else runBlocking { repo.allSessionIds() }

        val roots = ArrayList<SessionFilesAccess.DestRoot>()
        if (base != null) {
            mountedSessionFor(request.sessionId)?.takeIf { it != "terminal" }?.let { caller ->
                for (sub in com.openminis.app.sandbox.SessionMounts.SESSION_SUBDIRS) {
                    roots += SessionFilesAccess.DestRoot("/var/minis/$sub", com.openminis.app.sandbox.SessionMounts.sessionDir(base, caller, sub).path)
                }
            }
            for (sub in WRITABLE_GLOBAL_SUBDIRS) roots += SessionFilesAccess.DestRoot("/var/minis/$sub", java.io.File(base, "minis-global/$sub").path)
        }
        for ((guest, host) in writableMounts()) roots += SessionFilesAccess.DestRoot(guest, host)

        val env = SessionFilesAccess.Environment(
            sessionDir = if (exists) java.io.File(base, "minis-sessions/$sid") else null,
            knownSessionIds = known,
            guestCwd = request.cwd.takeIf { it.startsWith("/") },
            destRoots = roots.sortedBy { it.guest },
        )
        val envelope = JSONObject().put("tool", TOOL_NAME).put("action", "files")
        return when (val outcome = SessionFilesAccess.run(parsed, env)) {
            is SessionFilesAccess.Outcome.Ok -> {
                AppLogger.info(TAG, "[SessionsCLI] files ${parsed.action ?: "-"} on ${sid.take(8)} ok")
                envelope.put("ok", true).put("data", toJson(outcome.data)).put("timestamp", isoNow())
                NativeOffloadResult(0, plainSlashes(OffloadOutput.formatBody(envelope.toString(2), args)) + "\n")
            }
            is SessionFilesAccess.Outcome.Err -> {
                val f = outcome.failure
                AppLogger.info(TAG, "[SessionsCLI] files ${parsed.action ?: "-"} on ${sid.take(8)} failed: ${f.code.wire}")
                envelope.put("ok", false).put("error", toJson(f.errorObject)).put("timestamp", isoNow())
                NativeOffloadResult(
                    if (f.code.isUsage) EXIT_INVALID_ARGS else 1,
                    plainSlashes(OffloadOutput.formatBody(envelope.toString(2), args)) + "\n",
                )
            }
        }
    }

    // ─── arg parsing helpers ──────────────────────────────────────────

    private fun parseIds(args: OffloadArgs): List<String>? {
        val raw = args.get("ids") ?: return null
        val parts = raw.split(",").map { it.trim() }.filter { it.isNotEmpty() }
        return parts.takeIf { it.isNotEmpty() }
    }

    private fun parseKeywords(args: OffloadArgs): List<String>? {
        val raw = args.get("keywords") ?: return null
        // Split on any whitespace (the user may quote multi-word keywords
        // at the shell, in which case we get one big token containing a
        // space — collapse runs of whitespace into a single delimiter).
        val parts = raw.split(Regex("\\s+")).filter { it.isNotEmpty() }
        return parts.takeIf { it.isNotEmpty() }
    }

    private fun parseDate(raw: String?): Long? {
        if (raw.isNullOrBlank()) return null
        return runCatching {
            val sdf = SimpleDateFormat("yyyy-MM-dd", Locale.US)
            sdf.timeZone = TimeZone.getDefault()
            sdf.isLenient = false
            sdf.parse(raw)?.time
        }.getOrNull()
    }

    /**
     * Inclusive end-of-day: `--end 2025-03-31` includes everything up to
     * and including 2025-03-31 23:59:59.999. Adding (1 day - 1 ms) is
     * safer than (24h - 1ms) across DST transitions on devices that
     * don't run UTC. Mirrors iOS SessionsOffload.m L141-145.
     */
    private fun parseEndDate(raw: String?): Long? {
        val ms = parseDate(raw) ?: return null
        val cal = Calendar.getInstance().apply {
            timeInMillis = ms
            add(Calendar.DAY_OF_YEAR, 1)
        }
        return cal.timeInMillis - 1
    }

    private fun parseLimit(args: OffloadArgs): Int {
        val raw = args.getInt("limit") ?: return DEFAULT_LIMIT
        return raw.coerceIn(1, MAX_LIMIT)
    }

    // ─── envelope helpers ─────────────────────────────────────────────

    /**
     * [T-sessions-cli-update] `timestamp` (ISO 8601, local offset, as iOS
     * noff_format_date) is set for the commands specified together with iOS
     * (update, groups); the older commands keep their exact previous keys.
     */
    private fun emit(action: String, data: JSONObject, args: OffloadArgs, timestamp: Boolean = false): NativeOffloadResult {
        val envelope = JSONObject()
            .put("ok", true)
            .put("tool", TOOL_NAME)
            .put("action", action)
            .put("data", data)
        if (timestamp) envelope.put("timestamp", isoNow())
        return NativeOffloadResult(
            0,
            OffloadOutput.formatBody(envelope.toString(2), args) + "\n",
        )
    }

    private fun errorEnvelope(action: String, code: String, msg: String): JSONObject {
        return JSONObject()
            .put("ok", false)
            .put("tool", TOOL_NAME)
            .put("action", action)
            .put("data", JSONObject().put("error", code).put("message", msg))
    }

    companion object {
        /** [PAR-261111-04] `id_source` values (spec §5.4); ID_NONE never reaches output. */
        private const val ID_EXPLICIT = "explicit"
        private const val ID_CURRENT = "current_session"
        private const val ID_NONE = "none"

        /** [FEAT-261125-42] `send --model` named no model group or model entry. */
        internal const val MODEL_NOT_FOUND = "model_not_found"

        /** Spec §5.3 rule 3: no id and no calling chat. */
        internal const val NO_CURRENT_SESSION =
            "No current session: this command was not run from inside a chat (e.g. typed in the " +
                "terminal, or run by a Shortcut or script), so pass --id <session_id>. Use 'list' to find one."

        /**
         * [FEAT-261124-05] The global /var/minis folders `files cp` may write
         * into; `docs` (the read-only manual) is deliberately not one.
         */
        internal val WRITABLE_GLOBAL_SUBDIRS = listOf("memory", "skills", "shared", "mcp-servers")

        /** External mounts the user made writable, as PRoot binds them. */
        private fun defaultWritableMounts(): List<Pair<String, String>> =
            com.openminis.app.sandbox.PRootKernel.mountedFoldersStore?.entries?.value.orEmpty().mapNotNull { e ->
                val host = e.resolvedHostPath ?: return@mapNotNull null
                if (e.effectiveWritable) "/var/minis/mounts/${e.name}" to host else null
            }

        /** True when the first word that is not an option (or an option's value) is `files`. */
        internal fun filesSubcommand(argv: List<String>): Boolean {
            var i = 0
            while (i < argv.size) {
                val a = argv[i++]
                if (a in FILES_VALUE_OPTIONS) { i++; continue }
                if (a.length > 1 && a[0] == '-') continue
                return a == "files"
            }
            return false
        }

        private val FILES_VALUE_OPTIONS = setOf("--id", "--offset", "--limit")

        /**
         * [FEAT-261124-05] `files` argv, as iOS cmd_files reads it: --id /
         * --offset / --limit take the next word whatever it looks like
         * (`--key=value` also works here), --recursive / --force are flags,
         * other options (--compact, -q) are skipped, a lone "-" is a name.
         * [OffloadArgs] cannot be used: it would take the path after
         * `--recursive` for a flag only because the flag is declared, and a
         * path starting with "-" for an option.
         */
        internal fun parseFilesArgs(argv: List<String>): SessionFilesAccess.Request {
            var sessionId = ""
            var offset: String? = null
            var limit: String? = null
            var recursive = false
            var force = false
            val positional = ArrayList<String>()
            var i = 0
            while (i < argv.size) {
                val a = argv[i++]
                val eq = if (a.startsWith("--")) a.indexOf('=') else -1
                val key = if (eq > 0) a.substring(0, eq) else a
                if (key in FILES_VALUE_OPTIONS) {
                    val v = if (eq > 0) a.substring(eq + 1) else argv.getOrNull(i++).orEmpty()
                    when (key) {
                        "--id" -> sessionId = v
                        "--offset" -> offset = v
                        else -> limit = v
                    }
                    continue
                }
                if (a == "--recursive") { recursive = true; continue }
                if (a == "--force") { force = true; continue }
                if (a.length > 1 && a[0] == '-') continue
                positional.add(a)
            }
            // positional[0] is "files" itself.
            val action = positional.getOrNull(1)
            val takesDest = action == "cp"
            val firstExtra = if (takesDest) 4 else 3
            return SessionFilesAccess.Request(
                sessionId = sessionId,
                action = action,
                path = positional.getOrNull(2),
                dest = if (takesDest) positional.getOrNull(3) else null,
                recursive = recursive,
                force = force,
                offsetRaw = offset,
                limitRaw = limit,
                extraArgs = positional.drop(firstExtra),
            )
        }

        /**
         * Android's JSON writer escapes every "/" with a backslash. That is
         * valid JSON, but `files` answers with paths and with commands meant
         * to be run as they are, so they are printed with plain slashes.
         * Escapes are read pair by pair, so an escaped backslash that happens
         * to stand before a slash is left alone.
         */
        internal fun plainSlashes(json: String): String {
            if ("\\/" !in json) return json
            val out = StringBuilder(json.length)
            var i = 0
            while (i < json.length) {
                val c = json[i]
                if (c == '\\' && i + 1 < json.length) {
                    if (json[i + 1] != '/') out.append(c)
                    out.append(json[i + 1])
                    i += 2
                } else {
                    out.append(c)
                    i++
                }
            }
            return out.toString()
        }

        /** Maps and lists of plain values to org.json, keys in insertion order. */
        internal fun toJson(value: Any?): Any = when (value) {
            null -> JSONObject.NULL
            is Map<*, *> -> JSONObject().also { o -> for ((k, v) in value) o.put(k.toString(), toJson(v)) }
            is Iterable<*> -> JSONArray().also { a -> for (v in value) a.put(toJson(v)) }
            else -> value
        }

        private const val TAG = "SessionsOffload"
        private const val TOOL_NAME = "minis-sessions-cli"

        // [FIX-261130-04] `retry` error codes, the same strings as iOS
        // RerunTarget (bb28b2e5d) and the shared manual; they replace the
        // Android-only not_user_message / session_busy / retry_failed.
        internal const val RETRY_NOT_FOUND = "message_not_found"
        internal const val RETRY_NOT_USER = "not_a_user_message"
        internal const val RETRY_COMPACTED = "message_compacted"
        internal const val RETRY_BUSY = "busy"
        internal const val RETRY_NOT_STARTED = "retry_not_started"
        internal const val RETRY_NO_TEXT = "message_has_no_text"
        private val RETRY_CODES = setOf(
            RETRY_NOT_FOUND, RETRY_NOT_USER, RETRY_COMPACTED, RETRY_BUSY, RETRY_NOT_STARTED, RETRY_NO_TEXT, "no_provider",
        )
        private const val DEFAULT_LIMIT = 50
        private const val MAX_LIMIT = 100

        // iOS NOFF_EXIT_INVALID_ARGS — the shell convention is exit 2
        // for invalid CLI args, distinct from exit 1 for runtime errors.
        private const val EXIT_INVALID_ARGS = 2

        /** [T-sessions-cli-update] `--title-auto` gives up after this (shared spec 2.2). */
        private const val TITLE_AUTO_TIMEOUT_MS = 60_000L

        private fun isoNow(): String =
            SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ssXXX", Locale.US).format(Date())

        private val DATE_FMT = SimpleDateFormat("yyyy-MM-dd HH:mm", Locale.US).apply {
            timeZone = TimeZone.getDefault()
        }

        /**
         * [T-subagent-termination] The `status` data object, pure for tests.
         * Keys match iOS: session_id, title, model_name, is_running,
         * last_message, last_tool, updated_at, plus — when known —
         * last_tool_status, last_tool_result, parent_session_id and the
         * termination fields (termination_reason, termination_detail,
         * last_tool_name, partial_output_available, closing_attempted,
         * delivery_state, delivery_detail, ended_at).
         *
         * last_message is the last assistant text of the stored transcript;
         * when there is none (a run that ended on a tool result) it falls back
         * to the session's recorded last activity (the list preview), and
         * last_tool_result carries what the last tool returned.
         */
        internal fun statusData(
            session: com.openminis.app.data.db.ChatSessionEntity,
            rows: List<com.openminis.app.data.db.MessageEntity>,
            isRunning: Boolean,
            termination: com.openminis.app.agent.jobs.SubAgentTermination?,
            /** [T-sessions-cli-update] Name of the session's group, "" = ungrouped. */
            group: String = "",
        ): JSONObject {
            val (lastAssistant, tool) = com.openminis.app.agent.jobs.SubAgentTerminationRules.lastActivity(rows)
            val lastMessage = lastAssistant.ifEmpty { session.lastMessage.orEmpty() }
            val data = JSONObject()
                .put("session_id", session.id)
                .put("title", session.title.orEmpty())
                .put("model_name", session.modelId)
                .put("is_running", isRunning)
                .put("last_message", lastMessage)
                .put("last_tool", tool?.name.orEmpty())
                .put("updated_at", DATE_FMT.format(Date(session.updatedAt)))
                .put("group", group)
                .put("icon", session.category.orEmpty())
            tool?.let {
                if (it.status.isNotEmpty()) data.put("last_tool_status", it.status)
                if (it.summary.isNotEmpty()) data.put("last_tool_result", it.summary)
            }
            session.parentSessionId?.let { data.put("parent_session_id", it) }
            termination?.putPayload(data)
            return data
        }

        /**
         * [T-android-sessions-cli-tool-calls] `tool_calls` for one message:
         * `{tool_use_id, name, input}`, input being the stored input JSON as a
         * string (so the field has one type even when cut mid-JSON), capped at
         * the same [maxChars] as `text` with `input_truncated` when cut.
         */
        internal fun toolCallsJson(uses: List<com.openminis.app.data.repository.OffloadToolUse>, maxChars: Int): JSONArray {
            val out = JSONArray()
            for (tu in uses) {
                val call = JSONObject()
                    .put("tool_use_id", tu.toolUseId)
                    .put("name", tu.name)
                    .put("input", tu.input.take(maxChars))
                if (tu.input.length > maxChars) call.put("input_truncated", true)
                out.put(call)
            }
            return out
        }

        /** [T-android-sessions-cli-tool-calls] `tool_results`: `{tool_use_id, success, output}`, same cap. */
        internal fun toolResultsJson(results: List<com.openminis.app.data.repository.OffloadToolResult>, maxChars: Int): JSONArray {
            val out = JSONArray()
            for (tr in results) {
                val res = JSONObject()
                    .put("tool_use_id", tr.toolUseId)
                    .put("success", tr.success)
                    .put("output", tr.output.take(maxChars))
                if (tr.output.length > maxChars) res.put("output_truncated", true)
                out.put(res)
            }
            return out
        }

        private const val HELP_TEXT = """minis-sessions-cli - Query historical chat sessions and messages

USAGE:
  minis-sessions-cli <command> [options]

COMMANDS:
  list      List recent sessions (default: 50, max: 100)
  search    Search message content across sessions (requires --keywords)
  messages  Read messages from a specific session (requires --id)
  send      Send a prompt: starts a new session, or follows up one (--session)
  retry     Re-run a session from one of its user messages (requires --session)
  status    Get current status of a session (requires --id; sub agents:
            termination_reason, last_tool_status, last_tool_result,
            delivery_state, ...)
  update    Change a session's title, group and/or icon (requires --id)
  groups    List every group: [{name, session_count}]
  files     Read another session's files: ls / cat / cp / stat (requires --id)

OPTIONS:
  --keywords <words>    Space-separated keywords (AND logic, required for search)
  --ids <id1,id2,...>   Filter by comma-separated session IDs (list/search)
  --id <session_id>     Session to read (messages/status; default: the chat
                        running the command)
  --full                (messages only) Return full message text up to 50000 chars
  --tools               (messages only) Also return each message's tool calls:
                        tool_calls [{tool_use_id, name, input}] with the full
                        input JSON (e.g. the exact shell command), and
                        tool_results [{tool_use_id, success, output}].
                        Same per-field cap as text (600, or 50000 with --full).
  --offset <n>          Skip first n messages, 0-based (default: 0)
  --start <YYYY-MM-DD>  Filter results after this date (inclusive)
  --end <YYYY-MM-DD>    Filter results before this date (inclusive, end of day)
  --limit <n>           Max results (default: 50, max: 100)
  --group <name>        (list only) Only sessions in this group (exact name);
                        "" = only ungrouped sessions
  --help, -h            Show this help message
  --compact             Minimize JSON output
  -q, --quiet           Output only data field

UPDATE OPTIONS:
  --id <session_id>     Session to change (default: the chat running the command)
  --title <text>        New title (must not be empty)
  --title-auto          Regenerate the title automatically, like the app's
                        "Regenerate Title" (may also set the icon). Not with --title.
  --group <name>        Move into the group with exactly this name
                        (case-sensitive); created if missing. "" = ungroup.
  --icon <icon>         One of: code bug review devops device agent writing
                        research analysis creative chat math translation
                        health finance travel education design productivity
                        support other. "" = default icon. An icon set here
                        counts as the user's choice and is not replaced later.
  --icon-auto           Re-classify the icon alone from the conversation: the
                        title is not touched, and an icon the user picked is
                        kept (data.icon_auto = changed | unchanged |
                        kept_manual | no_answer). Not with --icon.
  At least one of --title / --title-auto / --group / --icon / --icon-auto is required;
  fields not given are left unchanged. data.changed lists the fields whose
  value actually changed.
  Errors: invalid_arguments, invalid_icon, session_not_found,
          not_allowed (sub agent sessions), title_auto_failed, icon_auto_failed.

DEFAULT SESSION:
  Run from inside a chat, update / status / messages act on that chat when
  --id is left out; data.id_source says "current_session" (defaulted) or
  "explicit". Typed in the terminal (or run with no chat), --id is required.
  send without --session still starts a new session.

SEND:
  send "<prompt>" [--session <session_id>] [--model <spec>]
  Hands the prompt over and returns at once: data.session_id, is_new_session,
  model_name, status (Running | Queued), queued. Poll `status --id <session_id>`
  and read the answer with `messages --id <session_id>`.
  --session <id>   Follow up this session instead of starting a new one.
  --model, -m <spec>  (new session only) What the new session runs on:
      "<group name>"       a model group by name, letter case ignored
                           (e.g. --model "Light Models"); the session is bound
                           to the group, so its fallback applies
      group:<id or name>   the same, said explicitly
      entry:<entry_id>     one exact model entry (a bare entry id also works)
      <model_id>           a model id, when exactly one visible entry serves it
    Names and ids: `minis-config get groups`, `minis-config get models`.
    Left out: the default model group, as a chat started by hand.
  Errors (ok:false, error, message): model_not_found (nothing matches, or the
  name is ambiguous - the message lists the choices), invalid_arguments (exit 2),
  session_not_found, session_unavailable, send_rejected, send_failed.

RETRY:
  retry --session <session_id> [--message <message_id>]
  Re-runs that session from a user message, like the Retry button: later
  messages are replaced by a new answer. --message is the message_id of a
  role=user message from `messages --id <session_id>` (default: the last user
  message). Returns at once: data.session_id, message_id, model_name, status
  (Retrying), prompt, deleted_message_count. Poll `status --id <session_id>`.
  --session is never defaulted, and the chat running the command cannot be
  retried (it would replace this very turn); for that, schedule it with
  `minis-scheduled create --target rerun --message <message_id> --after 1m`.
  Errors (ok:false, error, message): invalid_arguments (exit 2),
  session_not_found, message_not_found, not_a_user_message,
  message_compacted, message_has_no_text, busy (the chat or one of its sub
  agents is still running), no_provider, unavailable, retry_not_started.

FILES (read a session's own folders; paths are logical, never real disk paths):
  files --id <sid> ls [<path>] [--recursive]   List a folder (no path = the roots)
  files --id <sid> cat <path> [--offset N] [--limit N]
                           Print a UTF-8 text file: --limit characters (default
                           50000, max 200000) from --offset (default 0). A cut
                           result has data.next_offset and the next command in
                           data.next. Binary files are refused: use cp.
  files --id <sid> cp <path> [<dest>] [--recursive] [--force]
                           Copy into YOUR writable folders (/var/minis/workspace,
                           attachments, offloads, browser, memory, skills,
                           shared, mcp-servers, writable mounts). <dest> omitted
                           = the shell's working directory; relative = from it;
                           an existing folder = copy into it, same name. Never
                           overwrites without --force. Folders need --recursive
                           (symbolic links inside are skipped).
  files --id <sid> stat <path>   Type, size, dates, mode, text or binary
  <path> starts with workspace/, attachments/, offloads/ or browser/ (e.g.
  workspace/src/app.py). "..", ".", empty segments and absolute paths are
  refused; a symbolic link leading outside its folder is refused. The other
  session is only read, never changed. Every result has data.next (commands
  to run next); every error has error.error_code, error.message (with the
  values you passed) and error.hint (a command you can run as is):
    MISSING_ARGUMENT   no --id / action / path, or a bad number (exit 2)
    UNKNOWN_ACTION     action is not ls, cat, cp or stat (exit 2)
    ROOT_NOT_ALLOWED   path does not start with an allowed root (exit 2)
    PATH_ESCAPES_ROOT  "..", absolute path or link out of the root (exit 2);
                       error.suggested_path has the logical form when known
    LIMIT_EXCEEDED     --limit/--offset out of range, or a file over 16 MB
                       for cat (exit 2)
    SESSION_NOT_FOUND  no such session; error.matching_ids lists ids that
                       start with what you passed
    PATH_NOT_FOUND     error.parent_entries / error.closest list what exists
    IS_A_DIRECTORY     cat on a folder, or cp of a folder without --recursive
    NOT_A_FILE         a device, socket or pipe
    BINARY_FILE        cat on a non-text file; error.content_type and size
    DEST_EXISTS        cp target exists (add --force, or another name)
    DEST_NOT_WRITABLE  cp target outside your writable folders (listed in
                       error.writable_areas), or its folder is missing
    IO_ERROR           the copy or read failed (e.g. out of space)

OUTPUT (update):
  id, title, group, icon, changed (the fields whose value changed), id_source;
  with --icon-auto also icon_auto.

OUTPUT (groups):
  count, groups [{name, session_count}].

OUTPUT (list):
  Each session includes: session_id, title, group ("" = ungrouped), icon
  ("" = default), preview (first user message, 60 chars), source,
  started_at, last_active, message_count.

OUTPUT (search):
  Each message includes: session_id, message_id, role, created_at,
  snippet (up to 600 chars centered on keyword match).

OUTPUT (status):
  session_id, title, model_name, is_running, last_message, last_tool,
  updated_at, group, icon; when known: last_tool_status (success|failed|cancelled|running),
  last_tool_result (one-line summary), parent_session_id. Sub agent sessions
  also carry termination_reason (running|completed|timeout|tool_error|
  cancelled|interrupted|model_error|stalled), termination_detail, last_tool_name,
  partial_output_available, closing_attempted, delivery_state
  (inline|pending|delivered|queued|failed), delivery_detail, ended_at.

OUTPUT (messages):
  Each message includes: message_id, role, created_at, text (up to 600 chars
  by default; up to 50000 with --full). Messages longer than the cap carry
  "truncated": true. Response also includes: session_id, offset, limit, full,
  max_chars, total (total message count). With --tools each message also
  has tool_calls / tool_results (input_truncated / output_truncated when cut)
  and the response carries "tools": true.

WORKFLOW:
  1. Use 'list' or 'list --keywords <topic>' to find relevant sessions
  2. Use 'search --keywords <terms>' to find specific messages
  3. Use 'messages --id <session_id>' to read a conversation
  4. Use --offset to paginate through long conversations

EXAMPLES:
  minis-sessions-cli list
  minis-sessions-cli list --limit 10
  minis-sessions-cli list --keywords python flask
  minis-sessions-cli list --start 2025-01-01 --end 2025-03-31
  minis-sessions-cli search --keywords "API error" --limit 20
  minis-sessions-cli search --keywords deploy --ids abc123,def456
  minis-sessions-cli messages --id <session_id>
  minis-sessions-cli messages --id <session_id> --full
  minis-sessions-cli messages --id <session_id> --tools --full
  minis-sessions-cli messages --id <session_id> --offset 20 --limit 10
  minis-sessions-cli status --id <session_id>
  minis-sessions-cli list --group "Project A"
  minis-sessions-cli groups
  minis-sessions-cli update --id <session_id> --title "新标题" --group "项目A" --icon "code"
  minis-sessions-cli update --id <session_id> --group ""
  minis-sessions-cli update --id <session_id> --icon ""
  minis-sessions-cli files --id <session_id> ls workspace --recursive
  minis-sessions-cli files --id <session_id> cat workspace/notes.md --offset 50000
  minis-sessions-cli files --id <session_id> cp attachments/uploads/photo.jpg
  minis-sessions-cli files --id <session_id> cp workspace/project ./project --recursive
"""
    }
}
