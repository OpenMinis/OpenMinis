package com.openminis.app.ui.chat.search

import com.openminis.app.data.repository.SessionSearch
import com.openminis.app.ui.chat.FlatChatItem

/**
 * [FEAT-261112-04] The session list asks, the chat it opens answers: "land on
 * the message this search result quoted" (iOS ChatSearchJumpRequests,
 * 61e429a3e).
 *
 * One request at a time, for one chat. It is made only when a result row that
 * quotes a message is tapped; any other open clears it, so a chat opened
 * outside a search - or from a title-only result - opens where it always did.
 * A request nobody took lapses after [TTL_MS].
 */
object ChatSearchJumpRequests {
    const val TTL_MS = 20_000L

    private class Request(val sessionId: String, val terms: List<String>, val atMs: Long)

    @Volatile private var pending: Request? = null

    fun request(sessionId: String, terms: List<String>, nowMs: Long = System.currentTimeMillis()) {
        val kept = terms.filter { it.isNotBlank() }
        pending = if (kept.isEmpty()) null else Request(sessionId, kept, nowMs)
    }

    fun clear() {
        pending = null
    }

    /** The keywords to land on in [sessionId], once; null when there is no live request for it. */
    fun take(sessionId: String, nowMs: Long = System.currentTimeMillis()): List<String>? {
        val r = pending ?: return null
        if (r.sessionId != sessionId) return null
        pending = null
        return r.terms.takeIf { nowMs - r.atMs <= TTL_MS }
    }
}

/**
 * [FEAT-261112-04] Which row of an open chat a session-list result points at.
 *
 * The list quotes the NEWEST stored message that shows a keyword, and in it
 * the first hit in its text, then in a tool call's input, then in a tool's
 * name ([SessionSearch.searchSnippet]). The same order here, over the chat's
 * rows instead of the stored JSON:
 *  - a user bubble is one message;
 *  - an assistant message is cut into steps - text followed by the tool calls
 *    it made - because an agent run is stored as one row per step and the
 *    newest step is the newest message;
 *  - thinking, tool output and everything else the list does not search is
 *    never a target.
 * The keyword is the first one typed that the text holds, as the result line.
 */
internal object ChatSearchJump {
    data class Target(val rowKey: String, val term: String)

    private class Step(val messageId: String?) {
        val texts = ArrayList<Pair<FlatChatItem, String>>()
        val tools = ArrayList<FlatChatItem.AssistantToolUse>()
    }

    fun target(rows: List<FlatChatItem>, terms: List<String>): Target? {
        val wanted = terms.filter { it.isNotEmpty() }
        if (wanted.isEmpty() || rows.isEmpty()) return null
        val steps = ArrayList<Step>()
        var step: Step? = null
        fun stepFor(messageId: String, text: Boolean): Step {
            val cur = step
            if (cur != null && cur.messageId == messageId && !(text && cur.tools.isNotEmpty())) return cur
            return Step(messageId).also { steps.add(it); step = it }
        }
        for (row in rows) {
            when (row) {
                is FlatChatItem.UserBubble -> {
                    step = null
                    steps.add(Step(null).also { it.texts.add(row to SessionSearch.shownText(row.message.content)) })
                }
                is FlatChatItem.AssistantText ->
                    stepFor(row.messageId, text = true).texts.add(row to SessionSearch.shownText(row.block.content))
                is FlatChatItem.AssistantMarkdownBlock ->
                    stepFor(row.messageId, text = true).texts.add(row to SessionSearch.shownText(row.rawText))
                is FlatChatItem.AssistantLegacyContent ->
                    stepFor(row.messageId, text = true).texts.add(row to SessionSearch.shownText(row.content))
                is FlatChatItem.AssistantToolUse -> stepFor(row.messageId, text = false).tools.add(row)
                else -> Unit
            }
        }
        for (s in steps.asReversed()) {
            for (term in wanted) {
                s.texts.firstOrNull { it.second.contains(term, ignoreCase = true) }?.let { return Target(it.first.key, term) }
            }
            for (tool in s.tools) {
                val input = tool.block.toolArgs
                for (text in SessionSearch.toolInputStrings(input) + input) {
                    SessionSearch.firstHit(text, wanted)?.let { return Target(tool.key, it) }
                }
            }
            for (tool in s.tools) {
                SessionSearch.firstHit(tool.block.toolName, wanted)?.let { return Target(tool.key, it) }
            }
        }
        return null
    }
}
