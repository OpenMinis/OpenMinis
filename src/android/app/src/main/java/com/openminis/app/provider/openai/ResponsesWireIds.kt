package com.openminis.app.provider.openai

import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.WireToolIdMap

/**
 * [FIX-261102-10] The `id` and `call_id` values of one Responses request.
 *
 * A session can reach Responses with history from another provider, and Chat
 * Completions parsing keeps the upstream's call id verbatim. `shell_execute:3`
 * then became `fc_syn_shell_execute:3`, refused with
 *     400 Invalid 'input[11].id'
 * on every retry, because the request is rebuilt from the same history. The
 * error names only `id` and validation stops at the first failure, so nothing
 * shows that `call_id` accepts a colon: both are made legal.
 *
 * The rule, as on Windows dabfb2b6e: letters, digits, `_` and `-`, at most 64
 * characters, and an item id starts with `fc_`. A legal id goes out byte for
 * byte, which keeps prompt-cache prefixes, and takes its name before any
 * rewritten id can, whatever the order in the history. Anything else takes the
 * shared [com.openminis.app.data.model.wireToolId] form. A call and its output
 * agree because both are keyed by the raw call id, which also holds for a
 * result stored without the `|fc_…` half.
 *
 * Stored history keeps the raw ids, and [ResponsesToolPairing] runs afterwards
 * on these values, so it is unaware of any of this.
 */
internal class ResponsesWireIds(messages: List<LLMMessage>) {

    val calls = WireToolIdMap(keepAsIs = ::isLegalCallId)
    private val itemIds = HashMap<Pair<String, String?>, String>()
    private val takenItemIds = HashSet<String>()

    init {
        for (part in messages.asSequence().flatMap { it.contentParts }) {
            val raw = when (part) {
                is AgentContentPart.ToolUse -> part.id
                is AgentContentPart.ToolResult -> part.id
                else -> continue
            }
            val (call, item) = split(raw)
            if (isLegalCallId(call)) calls.idFor(call)
            if (item != null && isLegalItemId(item)) takenItemIds += item
        }
    }

    fun callId(rawCall: String): String = calls.idFor(rawCall)

    /**
     * [rawItem] when legal. Otherwise a synthetic label, which needs no server
     * record: `id` is a per-request label, the pairing key is `call_id`, and
     * requests carry `store: false`. Same input, same label, so a rebuilt
     * request keeps its prompt-cache prefix.
     */
    fun itemId(rawCall: String, rawItem: String?): String {
        if (rawItem != null && isLegalItemId(rawItem)) return rawItem
        return itemIds.getOrPut(rawCall to rawItem) {
            val base = "fc_syn_${callId(rawCall).takeLast(SYNTHETIC_TAIL)}"
            var id = base
            var n = 2
            while (!takenItemIds.add(id)) id = "$base-${n++}"
            id
        }
    }

    companion object {
        const val MAX_LENGTH = 64
        private const val SYNTHETIC_TAIL = 24
        private val LEGAL_CALL_ID = Regex("^[A-Za-z0-9_-]+$")
        private val LEGAL_ITEM_ID = Regex("^fc_[A-Za-z0-9_-]+$")

        fun isLegalCallId(id: String): Boolean = id.length <= MAX_LENGTH && LEGAL_CALL_ID.matches(id)

        fun isLegalItemId(id: String): Boolean = id.length <= MAX_LENGTH && LEGAL_ITEM_ID.matches(id)

        /** A stored `call_…|fc_…` as its call id and item id. */
        fun split(combined: String): Pair<String, String?> {
            val sep = combined.indexOf('|')
            return if (sep < 0) combined to null
            else combined.substring(0, sep) to combined.substring(sep + 1)
        }
    }
}
