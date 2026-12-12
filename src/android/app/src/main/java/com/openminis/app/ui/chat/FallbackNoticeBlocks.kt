package com.openminis.app.ui.chat

/**
 * [FIX-261114-47] Puts the "Switched to ..." notice at the head of a bubble's
 * blocks and says where the running turn's blocks start afterwards. Port of
 * the second half of iOS 8c7042928 (FIX-261114-01).
 *
 * One assistant bubble holds every turn of an agent loop, and the loop keeps
 * the index of the first block of the turn it is streaming: blocks before it
 * are already in the history. A fallback inside a turn used to insert the
 * notice at index 0 and leave that index as it was. In a later turn of the
 * bubble (index above 0) and with no earlier notice to replace, every block
 * moved up by one, so the last committed block fell into "this turn": its
 * tool call was stored again with the new turn (one call id in two assistant
 * turns), and a retry's rollback removed its card from the bubble.
 *
 * Tool results are not affected: they are written to the block found by the
 * call's id, never by a recorded index.
 */
internal object FallbackNoticeBlocks {

    /**
     * Replaces any notice in [blocks] with [notice] at index 0.
     *
     * @return the index of the running turn's first block after the change:
     *   always past the notice. [FIX-261115-10] A first-turn notice used to
     *   stay inside the turn's slice (0 stayed 0), so the rollback before a
     *   retry of the new model removed it with the failed attempt's blocks.
     *   The notice is never part of what a turn stores, so nothing else
     *   changes for the turn.
     */
    fun put(blocks: MutableList<AssistantBlock>, turnStart: Int, notice: AssistantBlock): Int =
        synchronized(blocks) {
            var removedBefore = 0
            for (i in blocks.indices.reversed()) {
                if (blocks[i].kind != "info") continue
                blocks.removeAt(i)
                if (i < turnStart) removedBefore++
            }
            blocks.add(0, notice)
            turnStart.coerceAtLeast(0) - removedBefore + 1
        }
}
