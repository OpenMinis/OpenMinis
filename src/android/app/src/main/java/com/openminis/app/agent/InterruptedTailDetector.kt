package com.openminis.app.agent

import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.model.LLMMessage

/**
 * Which "the agent loop stopped early" shape a session's tail matches.
 *
 * Extracted from `ChatViewModel.loadSession` so the rule can be tested
 * directly: it decides whether the user gets a Resume affordance at all, and
 * a wrong answer is invisible in code review — either the banner never
 * appears (the GH#262/#263 report) or it appears over a turn that is simply
 * still waiting.
 */
enum class InterruptedTailShape {
    /** Tools completed, but the follow-up model call never fired. */
    TOOL_RESULT_TAIL,

    /** The model asked for tools that never executed. */
    ASSISTANT_TOOL_USE,

    /** The synthetic "user stopped the previous response" reminder was
     *  committed, but `resume()` never re-entered the loop. */
    CONTINUE_REMINDER,

    /**
     * A plain-text user turn with NO reply after it at all (GH#262/#263).
     *
     * `send()` persists the user row BEFORE the reply lands, and
     * `persistAssistantTurn()` drops an assistant row that has no parts — so a
     * process death in between (or a first-turn network failure, where
     * `setInlineError` has no assistant row to attach to) leaves a tail that
     * looks finished but never got an answer.
     */
    UNANSWERED_USER_TURN,

    /**
     * [PAR-261101-05] An assistant row with nothing in it: the carrier row an
     * early error leaves (`persistTurnError`). Resumable, as the user turn
     * before it would have been with no such row.
     */
    EMPTY_ASSISTANT,

    /** Not interrupted. */
    NONE,
}

object InterruptedTailDetector {

    /**
     * [T-port-user-ask-recovery] The tail is an assistant turn whose tool calls
     * include a user_ask question still waiting for the user (restored after a
     * kill). Not interrupted: the question's card is the affordance, and a
     * Resume banner would re-run the call and ask again.
     */
    fun awaitsUserAnswer(lastEntry: LLMMessage?, pendingToolCallIds: Set<String>): Boolean {
        if (lastEntry == null || pendingToolCallIds.isEmpty() || lastEntry.role != LLMMessage.Role.ASSISTANT) return false
        return lastEntry.contentParts.any { it is AgentContentPart.ToolUse && it.id in pendingToolCallIds }
    }

    /** Marker text of the synthetic continue reminder (see `resume()`). */
    const val CONTINUE_REMINDER_MARKER = "The user stopped the previous response"

    /** [PAR-261101-05] A part, reduced to what the rule reads. */
    sealed interface Part {
        data class Text(val text: String) : Part
        object ToolUse : Part
        object ToolResult : Part
        object Other : Part
    }

    /**
     * [PAR-261101-05] The one rule for the chat's Resume and the session
     * list's PAUSED badge (iOS InterruptedTail, 2e6947189). The two had
     * drifted: only the chat knew an unanswered user turn, so a chat offered
     * Resume with no badge on the list, and the launch reconcile even removed
     * a PAUSED the chat had set.
     *
     * Callers MUST additionally gate on "nothing is currently streaming"
     * (`!isStreaming && !SessionActivityTracker.isActive(sid)`). This function
     * deliberately knows nothing about liveness: it answers "what shape is
     * this tail", not "is it safe to offer Resume", and conflating the two is
     * how a still-waiting turn would get a Resume banner.
     */
    fun shape(isUser: Boolean, parts: List<Part>): InterruptedTailShape {
        if (isUser) {
            val first = parts.singleOrNull() as? Part.Text
            return when {
                // Order matters: the first two describe a turn that was
                // mid-flight; the third describes one that never started.
                parts.isNotEmpty() && parts.all { it is Part.ToolResult } -> InterruptedTailShape.TOOL_RESULT_TAIL
                first != null && first.text.contains(CONTINUE_REMINDER_MARKER) -> InterruptedTailShape.CONTINUE_REMINDER
                // An EMPTY user turn is not a recoverable shape: there is
                // nothing to answer, and re-sending it would post a
                // content-less message the API rejects.
                parts.isEmpty() -> InterruptedTailShape.NONE
                else -> InterruptedTailShape.UNANSWERED_USER_TURN
            }
        }
        if (parts.any { it is Part.ToolUse }) return InterruptedTailShape.ASSISTANT_TOOL_USE
        val hasContent = parts.any { it !is Part.Text || it.text.isNotBlank() }
        // A plain assistant reply IS the completed turn.
        return if (hasContent) InterruptedTailShape.NONE else InterruptedTailShape.EMPTY_ASSISTANT
    }

    /**
     * Classify [lastEntry] - the final entry of `agentHistory`. A message that
     * holds its text in `content` and has no parts counts as one text part.
     */
    fun classify(lastEntry: LLMMessage?): InterruptedTailShape {
        if (lastEntry == null) return InterruptedTailShape.NONE
        val isUser = when (lastEntry.role) {
            LLMMessage.Role.USER -> true
            LLMMessage.Role.ASSISTANT -> false
            else -> return InterruptedTailShape.NONE
        }
        val parts = lastEntry.contentParts.map {
            when (it) {
                is AgentContentPart.Text -> Part.Text(it.text)
                is AgentContentPart.ToolUse -> Part.ToolUse
                is AgentContentPart.ToolResult -> Part.ToolResult
                else -> Part.Other
            }
        }.ifEmpty { if (lastEntry.content.isBlank()) emptyList() else listOf(Part.Text(lastEntry.content)) }
        return shape(isUser, parts)
    }

    /**
     * [PAR-261101-05] [classify] over a stored row: `parts_json`, whose part
     * discriminator is the JSON "type" field ("toolUse" / "toolResult" /
     * "text", the @SerialName values of ContentPart) with the text in "value".
     * Unreadable JSON is not interrupted.
     */
    fun classifyStored(role: String, partsJson: String): InterruptedTailShape {
        val isUser = when (role.uppercase()) {
            "USER" -> true
            "ASSISTANT" -> false
            else -> return InterruptedTailShape.NONE
        }
        val arr = runCatching { org.json.JSONArray(partsJson) }.getOrNull() ?: return InterruptedTailShape.NONE
        val parts = (0 until arr.length()).mapNotNull { i ->
            val o = arr.optJSONObject(i) ?: return@mapNotNull null
            when (o.optString("type")) {
                "text" -> Part.Text(o.optString("value"))
                "toolUse" -> Part.ToolUse
                "toolResult" -> Part.ToolResult
                else -> Part.Other
            }
        }
        return shape(isUser, parts)
    }

    /** True when the tail is any recoverable shape. */
    fun isInterrupted(lastEntry: LLMMessage?): Boolean =
        classify(lastEntry) != InterruptedTailShape.NONE
}
