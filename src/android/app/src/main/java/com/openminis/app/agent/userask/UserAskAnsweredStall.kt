package com.openminis.app.agent.userask

import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.model.LLMMessage
import org.json.JSONObject

/**
 * [FIX-261125-UA] The model got the user's answers to a question card and
 * then ended its turn with a short line and no tool call ("the card is sent,
 * pick and I'll go on"), so the run stopped although the user had already
 * chosen. Field case on iOS (session 2F90102C): twice in one session, both
 * times the same phrase, copied from a deferred card's history.
 *
 * Decided on structure only, never on wording (any language): the reply
 * directly follows a user_ask result with at least one real answer, it calls
 * no tool, and it is short. Then ONE hidden reminder goes back and the loop
 * runs once more; the reminder lets the model end silently when the choice
 * means nothing more to do, and that empty reply is a normal end.
 */
object UserAskAnsweredStall {

    /** Replies at least this long (trimmed) are taken as a real summary and left alone. */
    const val SHORT_REPLY_CHARS = 200

    const val REMINDER =
        "<system-reminder>The user has already answered your question card — the answers are in the user_ask result above. " +
            "Carry on with what they chose. If their choice means nothing more to do, end your turn without replying.</system-reminder>"

    /**
     * Statuses that are the user's own decision to go on with. Dismissed,
     * timeout and unavailable are not (the user may have meant to stop), and
     * neither is denied (not doing the action is the answer).
     */
    private val ANSWERED = setOf(
        UserAskResultStatus.ANSWERED,
        UserAskResultStatus.OTHER,
        UserAskResultStatus.DELEGATED,
        UserAskResultStatus.APPROVED,
    )

    /** Whether one stored user_ask result holds at least one real answer (a deferred card's late result never does). */
    fun hasAnswer(resultJson: String): Boolean {
        if (runCatching { JSONObject(resultJson).optBoolean("deferred", false) }.getOrDefault(false)) return false
        return UserAskResolver.parseResults(resultJson).any { it.status in ANSWERED }
    }

    /**
     * The user_ask results in the message right before the model's reply,
     * which is the last entry of [history]. Empty when the reply does not
     * directly follow a tool batch holding a user_ask result.
     */
    fun userAskResultsBeforeReply(history: List<LLMMessage>): List<String> {
        if (history.size < 2) return emptyList()
        if (history.last().role != LLMMessage.Role.ASSISTANT) return emptyList()
        val prev = history[history.size - 2]
        if (prev.role != LLMMessage.Role.USER) return emptyList()
        return prev.contentParts
            .filterIsInstance<AgentContentPart.ToolResult>()
            .filter { it.name == UserAskPromptText.TOOL_NAME && !it.isError }
            .map { it.content }
    }

    fun shouldNudge(
        userAskResults: List<String>,
        replyText: String,
        hasToolCalls: Boolean,
        exposed: Boolean,
        deferredRun: Boolean,
        isHelper: Boolean,
        endTurn: Boolean,
        cancelled: Boolean,
        userPromptWaiting: Boolean,
        alreadyNudged: Boolean,
    ): Boolean {
        if (!exposed || deferredRun || isHelper) return false
        if (!endTurn || hasToolCalls || cancelled || userPromptWaiting || alreadyNudged) return false
        if (replyText.trim().length >= SHORT_REPLY_CHARS) return false
        return userAskResults.any(::hasAnswer)
    }

    /** The turn right after the reminder may end with nothing: that is the model choosing to stop, not an empty turn. */
    fun exemptsEmptyReply(nudgeTurn: Int, turn: Int): Boolean = nudgeTurn >= 0 && turn == nudgeTurn + 1
}
