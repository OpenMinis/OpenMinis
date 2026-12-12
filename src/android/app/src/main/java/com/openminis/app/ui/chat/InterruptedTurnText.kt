package com.openminis.app.ui.chat

/**
 * [FIX-261027-02] The text a Stop has to commit as the interrupted turn: only
 * what the model wrote in the turn that was cut short, never the bubble's
 * earlier turns.
 *
 * One assistant bubble holds every turn of an agent loop. Its `content` is the
 * text of all those turns joined, and its text blocks hold the same text again
 * segment by segment. The Stop cleanup used to commit `content` plus every text
 * block, so a Stop during a later turn's thinking re-saved text the agent loop
 * had already committed with an earlier turn - twice, once from each copy.
 * Field report (2026-10-27): after a Stop, Continue and a crash, the reloaded
 * chat showed the reply sentence three times, once before the tool group and
 * twice after it.
 *
 * [from] is the index of the first block the agent loop has not committed to
 * the history yet (null when the loop did not say, e.g. the bubble is not its
 * live one). Without it, everything after the last tool call is taken: a new
 * turn only starts once the previous turn's tool calls are committed.
 */
internal object InterruptedTurnText {

    fun uncommitted(content: String, blocks: List<AssistantBlock>, from: Int?): String {
        val start = from?.coerceIn(0, blocks.size)
            ?: (blocks.indexOfLast { it.kind == "tool_use" } + 1)
        // No text blocks at all: `content` is the only copy of the text.
        if (start == 0 && blocks.none { it.kind == "text" }) return content
        return blocks.drop(start)
            .filter { it.kind == "text" && it.content.isNotEmpty() }
            .joinToString("\n") { it.content }
    }
}
