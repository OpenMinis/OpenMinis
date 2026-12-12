package com.openminis.app.ui.sessions

import android.content.Context
import android.util.Log
import com.openminis.app.data.SessionCategoryCatalog
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.ThinkingLevel
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.data.repository.ProviderRepository
import com.openminis.app.logging.AppLogger
import com.openminis.app.ui.chat.TitlePrompt
import org.json.JSONObject

/**
 * [GH#210] Regenerate Title - the session list's "Regenerate Title" and
 * `minis-sessions-cli update --title-auto` [T-sessions-cli-update] run this
 * one implementation. Moved verbatim out of SessionListViewModel so a
 * caller without the list's ViewModel (the in-shell CLI) gets the same
 * candidates, prompt, write and first-message fallback.
 */
class SessionTitleRegenerator(
    private val chatRepository: ChatRepository,
    private val providerRepository: ProviderRepository,
    private val context: Context,
) {
    private companion object {
        const val TAG = "SessionListVM"

        /**
         * The placeholder ChatViewModel writes for a session whose title has
         * not been generated yet. The fallback path keys off this exact string
         * (plus null/blank), which is what keeps a user-typed title from ever
         * being overwritten.
         */
        const val NEW_CHAT_TITLE = "New Chat"
    }

    /**
     * [GH#210] Generate a title for [id] purely from what is in the DB.
     *
     * Takes no ViewModel state, so the same code serves any USER-INITIATED
     * entry point. It is deliberately never called automatically: an implicit
     * LLM request the user did not ask for — e.g. sweeping untitled sessions
     * at list load — would mean a burst of hidden network calls at startup,
     * which is not an acceptable trade for a cosmetic title.
     *
     * @param origin tags the log line so different entry points can be told
     *   apart when reconciling dispatch against outcome.
     * @return true when a title was written (LLM or fallback).
     */
    suspend fun regenerate(id: String, origin: String): Boolean {
        val startedAt = System.currentTimeMillis()
        var firstUserRaw: String? = null
        try {
                val session = chatRepository.getSession(id) ?: return false
                val messages = chatRepository.loadMessages(id)
                if (messages.isEmpty()) return false

                // [T-titlegen-context-first-last-pair] Summary = first user +
                // first assistant, plus (when the session has more than one user
                // turn) the last user + last assistant, each truncated to 200
                // chars — so a regenerated title reflects a mid/late topic shift
                // rather than only the opener.
                val userMessages = messages.filter { it.role == "user" }
                // Keep the untruncated first user message for the fallback path.
                firstUserRaw = userMessages.firstOrNull()?.let { extractText(it.partsJson) }
                val userText = firstUserRaw?.take(200) ?: return false
                // First/last assistant *text* message — skip tool-only messages
                // whose extracted text is blank so the summary carries real prose.
                val assistantTexts = messages.filter { it.role == "assistant" }
                    .map { extractText(it.partsJson) }
                    .filter { it.isNotBlank() }
                val firstAssistantText = assistantTexts.firstOrNull()?.take(200) ?: ""
                val hasMultipleUserTurns = userMessages.size > 1
                val lastUserText = if (hasMultipleUserTurns) userMessages.lastOrNull()?.let { extractText(it.partsJson) }?.take(200) ?: "" else ""
                val lastAssistantText = if (hasMultipleUserTurns) assistantTexts.lastOrNull()?.take(200) ?: "" else ""

                val prompt = buildPrompt(
                    groupName = chatRepository.sessionGroupName(id),
                    userText, firstAssistantText, lastUserText, lastAssistantText,
                )

                // [T-titlegen-group-order] Candidates in iOS order (title sub
                // group → the session's own model/group → default primary
                // group → every other eligible model), each GROUP walked whole
                // in the order the agent loop falls back through it — not just
                // its first member. T334 eligibility and availability are
                // applied inside. See TitleCandidates.
                val candidates = com.openminis.app.ui.chat.TitleCandidates.forSession(
                    providerRepository,
                    sessionId = id,
                    primary = com.openminis.app.ui.chat.TitleCandidates.PrimarySource.parse(session.modelBinding),
                    sessionModelId = session.modelId,
                )
                val written = com.openminis.app.ui.chat.TitleCandidates.walk(candidates, origin = origin) { entry ->
                    // [T-android-opencode-subtask-session] Regenerate is this
                    // chat's traffic: tagged with the chat's id so an OpenCode
                    // Go title model gets `x-opencode-session`.
                    val provider = com.openminis.app.ui.chat.TitleCandidates.providerFor(
                        providerRepository, context, entry, sessionId = id,
                    ) ?: return@walk null
                    AppLogger.info(
                        "TitleGen",
                        "dispatch origin=$origin session=${id.take(8)} model=${entry.model.id}",
                    )
                    // T334: reasoning models burn the whole budget on hidden
                    // thinking before emitting content; give them room.
                    val titleMaxTokens = if (entry.model.supportsReasoning == true) 2048 else 100
                    // [T-android-titlegen-reasoning] thinking OFF, matching iOS
                    // callSubModelForTitle and the auto-title path; the T334
                    // budget bump stays as a net where OFF is a no-op (Qwen3).
                    val response = provider.sendMessage(
                        messages = listOf(LLMMessage(role = LLMMessage.Role.USER, content = prompt)),
                        // [T-android-titlegen-systemprompt-unify] Shared with the
                        // auto path; passed bare (the OAuth Claude Code prefix is
                        // handled at the provider layer).
                        systemPrompt = com.openminis.app.ui.chat.TITLE_GEN_SYSTEM_PROMPT,
                        maxTokens = titleMaxTokens,
                        // [T-android-titlegen-temperature] null so the field is
                        // omitted — gpt-5.x 400s on anything but 1.
                        temperature = null,
                        thinkingLevel = ThinkingLevel.OFF,
                    )
                    val (title, category) = parseTitleAndCategory(response.text)
                    if (title.isEmpty()) {
                        // T334: an empty result is a failure of THIS candidate
                        // (often budget exhaustion on a reasoning model) — log
                        // why and let the walk try the next one.
                        Log.w(
                            TAG,
                            "Title regen empty from ${entry.model.displayName}: " +
                                "stopReason=${response.stopReason} textLen=${response.text.length} " +
                                "maxTokens=$titleMaxTokens supportsReasoning=${entry.model.supportsReasoning}",
                        )
                        return@walk null
                    }
                    chatRepository.updateSessionTitleAndCategory(id, title, category)
                    AppLogger.info(
                        "TitleGen",
                        "outcome=set origin=$origin session=${id.take(8)} " +
                            "model=${entry.model.id} elapsedMs=${System.currentTimeMillis() - startedAt}",
                    )
                    true
                }
                if (written == true) return true
            AppLogger.warning(
                "TitleGen",
                "outcome=no-title origin=$origin session=${id.take(8)} " +
                    "reason=all-candidates-exhausted " +
                    "elapsedMs=${System.currentTimeMillis() - startedAt}",
            )
        } catch (e: Exception) {
            AppLogger.warning(
                "TitleGen",
                "outcome=exception origin=$origin session=${id.take(8)} " +
                    "${e.javaClass.simpleName}: ${e.message?.take(200)} " +
                    "elapsedMs=${System.currentTimeMillis() - startedAt}",
            )
        }
        // Every failure exit lands here. Mirrors iOS applyFallbackTitle: the
        // session must never be left permanently untitled just because the LLM
        // was unreachable.
        return applyFallbackTitle(id, firstUserRaw, origin)
    }

    /**
     * [GH#210] Write a title derived from the first user message.
     *
     * Mirrors iOS `applyFallbackTitle` — including its re-read of the session
     * immediately before writing. That re-check is the guard that keeps this
     * from clobbering a title the user typed (or a concurrent attempt set)
     * while the LLM call was in flight, which can be tens of seconds.
     */
    private suspend fun applyFallbackTitle(id: String, firstUserRaw: String?, origin: String): Boolean {
        val current = chatRepository.getSession(id)?.title?.trim()
        if (!current.isNullOrEmpty() && current != NEW_CHAT_TITLE) {
            AppLogger.info(
                "TitleGen",
                "outcome=fallback-skipped origin=$origin session=${id.take(8)} reason=already-titled",
            )
            return false
        }
        val cleaned = fallbackTitleFrom(firstUserRaw)
        if (cleaned == null) {
            AppLogger.warning(
                "TitleGen",
                "outcome=fallback-unavailable origin=$origin session=${id.take(8)} " +
                    "reason=first-user-message-empty-after-cleanup",
            )
            return false
        }
        chatRepository.updateSessionTitle(id, cleaned)
        // Length only — never the prompt text itself.
        AppLogger.info(
            "TitleGen",
            "outcome=fallback origin=$origin session=${id.take(8)} titleLen=${cleaned.length}",
        )
        return true
    }

    /**
     * Strip the composer's `<user-attached-files>` block, collapse whitespace
     * and truncate to 30 chars. Same shape as iOS `fallbackTitle(fromFirst‑
     * UserMessage:)` and ChatViewModel.applyFallbackTitleFromFirstMessage, so
     * a title recovered here is indistinguishable from one written by the auto
     * path. Returns null when nothing usable remains.
     */
    private fun fallbackTitleFrom(raw: String?): String? {
        var text = raw ?: return null
        val startIdx = text.indexOf("<user-attached-files>")
        if (startIdx >= 0) {
            val endTag = "</user-attached-files>"
            val endIdx = text.indexOf(endTag, startIdx)
            text = if (endIdx >= 0) {
                text.substring(0, startIdx) + text.substring(endIdx + endTag.length)
            } else {
                text.substring(0, startIdx)
            }
        }
        val cleaned = text.replace(Regex("\\s+"), " ").trim()
        if (cleaned.isEmpty()) return null
        return if (cleaned.length > 30) cleaned.take(30).trimEnd() + "…" else cleaned
    }

    private fun extractText(partsJson: String): String {
        return try {
            val arr = org.json.JSONArray(partsJson)
            (0 until arr.length()).mapNotNull { i ->
                val obj = arr.getJSONObject(i)
                if (obj.optString("type") != "text") return@mapNotNull null
                val value = obj.optString("value")
                // [T-android-retry-attachment-loss] The user-message
                // <user-attached-files> XML is now persisted as a text part so
                // the model keeps file paths across retry/reload. Drop it from
                // session-list previews + search snippets so the inventory XML
                // never surfaces as visible session content (iOS strips it the
                // same way in ChatStore.toChatMessage).
                if (value.contains("<user-attached-files>")) {
                    val start = value.indexOf("<user-attached-files>")
                    val endTag = "</user-attached-files>"
                    val end = value.indexOf(endTag, start)
                    val cleaned = if (end >= 0) {
                        value.substring(0, start) + value.substring(end + endTag.length)
                    } else {
                        value.substring(0, start)
                    }.trim()
                    cleaned.ifEmpty { null }
                } else {
                    value
                }
            }.joinToString("\n")
        } catch (_: Exception) {
            partsJson
        }
    }

    /**
     * [FEAT-261113-06] The user prompt: the shared head (what to produce, the
     * categories), the JSON example, then the conversation - led by the
     * "Group:" line when the session is filed in a group.
     */
    private fun buildPrompt(
        groupName: String?,
        userText: String,
        firstAssistantText: String,
        lastUserText: String,
        lastAssistantText: String,
    ): String = buildString {
        append(TitlePrompt.HEAD)
        append("You MUST respond with valid JSON only. Example:\n")
        append("{\"title\": \"Debug Login Page Issue\", \"category\": \"code\"}\n\n")
        append(SessionCategoryCatalog.groupLine(groupName))
        append("User: $userText\n")
        if (firstAssistantText.isNotEmpty()) append("Assistant: $firstAssistantText\n")
        if (lastUserText.isNotEmpty()) append("User: $lastUserText\n")
        if (lastAssistantText.isNotEmpty()) append("Assistant: $lastAssistantText\n")
        append(com.openminis.app.ui.chat.titleLanguageDirective())
    }

    // ── [FEAT-261113-06] Icon-only re-classification ────────────────────

    /**
     * "Regenerate Icon" and `minis-sessions-cli update --icon-auto`: the
     * icon alone, from the stored conversation. The title is not touched and
     * no group is suggested. An icon the user picked (or a rule set) is kept
     * before any model call - see [SessionIconReclassifier].
     *
     * @throws IllegalStateException when no title model gave an answer.
     */
    suspend fun reclassifyIcon(id: String, origin: String): IconAutoOutcome =
        SessionIconReclassifier(chatRepository) { session -> classify(session, origin) }.run(id)

    /**
     * Ask the title model for [session]'s category. Null when there is no
     * conversation to read, or the model answered without a category.
     */
    private suspend fun classify(session: com.openminis.app.data.db.ChatSessionEntity, origin: String): String? {
        val id = session.id
        val messages = chatRepository.loadMessages(id)
        val userMessages = messages.filter { it.role == "user" }
        val userText = userMessages.firstOrNull()?.let { extractText(it.partsJson) }?.take(200)
            ?.takeIf { it.isNotBlank() } ?: return null
        val assistantTexts = messages.filter { it.role == "assistant" }
            .map { extractText(it.partsJson) }
            .filter { it.isNotBlank() }
        val more = userMessages.size > 1
        val prompt = buildPrompt(
            groupName = chatRepository.sessionGroupName(id),
            userText = userText,
            firstAssistantText = assistantTexts.firstOrNull()?.take(200) ?: "",
            lastUserText = if (more) userMessages.lastOrNull()?.let { extractText(it.partsJson) }?.take(200) ?: "" else "",
            lastAssistantText = if (more) assistantTexts.lastOrNull()?.take(200) ?: "" else "",
        )
        val candidates = com.openminis.app.ui.chat.TitleCandidates.forSession(
            providerRepository,
            sessionId = id,
            primary = com.openminis.app.ui.chat.TitleCandidates.PrimarySource.parse(session.modelBinding),
            sessionModelId = session.modelId,
        )
        // A candidate that answers without a usable category is passed over
        // for the next one, as on iOS; that is "no answer", not a failure.
        var answered = false
        val answer = com.openminis.app.ui.chat.TitleCandidates.walk(candidates, origin = origin) { entry ->
            val provider = com.openminis.app.ui.chat.TitleCandidates.providerFor(
                providerRepository, context, entry, sessionId = id,
            ) ?: return@walk null
            AppLogger.info("TitleGen", "dispatch origin=$origin session=${id.take(8)} model=${entry.model.id} icon-only")
            val response = provider.sendMessage(
                messages = listOf(LLMMessage(role = LLMMessage.Role.USER, content = prompt)),
                systemPrompt = com.openminis.app.ui.chat.TITLE_GEN_SYSTEM_PROMPT,
                maxTokens = if (entry.model.supportsReasoning == true) 2048 else 100,
                temperature = null,
                thinkingLevel = ThinkingLevel.OFF,
            )
            val (title, category) = parseTitleAndCategory(response.text)
            if (category == null && title.isNotEmpty()) answered = true
            category
        }
        if (answer == null && !answered) throw IllegalStateException("No title model gave an answer.")
        AppLogger.info("TitleGen", "outcome=icon origin=$origin session=${id.take(8)} category='${answer.orEmpty()}'")
        return answer
    }
}

/** [FEAT-261113-06] How an icon-only re-classification ended; [wire] is the CLI's `icon_auto`. */
enum class IconAutoOutcome(val wire: String) {
    CHANGED("changed"),

    /** The model's answer is the icon already in place. */
    UNCHANGED("unchanged"),

    /** A user's choice or a rule stands: no model call was made. */
    KEPT("kept_manual"),

    /** No conversation to read, or no usable answer. */
    NO_ANSWER("no_answer"),
}

/**
 * [FEAT-261113-06] The rules around one icon-only re-classification, apart
 * from the model call ([classify]) so they can be tested: a sub agent's
 * session and an icon the user picked are kept WITHOUT calling the model, an
 * answer outside the catalog is no answer, and the write itself refuses a
 * manual icon once more (the user may have picked one while the model ran).
 */
class SessionIconReclassifier(
    private val chatRepository: ChatRepository,
    private val classify: suspend (com.openminis.app.data.db.ChatSessionEntity) -> String?,
) {
    suspend fun run(id: String): IconAutoOutcome {
        val session = chatRepository.getSession(id) ?: return IconAutoOutcome.NO_ANSWER
        if (session.isChild || !com.openminis.app.data.CategorySource.automaticMayReplace(session.categorySource)) {
            return IconAutoOutcome.KEPT
        }
        val category = SessionCategoryCatalog.normalized(classify(session)) ?: return IconAutoOutcome.NO_ANSWER
        return if (chatRepository.updateSessionCategoryAuto(id, category)) IconAutoOutcome.CHANGED else IconAutoOutcome.UNCHANGED
    }
}

/**
 * The title model's answer as (title, category). The category is a catalog
 * key or null: [FEAT-261113-06] an answer outside the list is no icon.
 */
internal fun parseTitleAndCategory(text: String): Pair<String, String?> {
    val cleaned = text.trim()
        .removePrefix("```json").removePrefix("```")
        .removeSuffix("```").trim()
    try {
        val json = JSONObject(cleaned)
        val title = json.optString("title", "").trim()
        val category = SessionCategoryCatalog.normalized(json.optString("category", ""))
        if (title.isNotEmpty()) return title to category
    } catch (_: Exception) {}
    val titleMatch = Regex("\"title\"\\s*:\\s*\"([^\"]+)\"").find(cleaned)
    val catMatch = Regex("\"category\"\\s*:\\s*\"([^\"]+)\"").find(cleaned)
    if (titleMatch != null) {
        return titleMatch.groupValues[1].trim() to SessionCategoryCatalog.normalized(catMatch?.groupValues?.getOrNull(1))
    }
    val firstLine = cleaned.lines().firstOrNull()?.trim() ?: ""
    return firstLine.take(50) to null
}
