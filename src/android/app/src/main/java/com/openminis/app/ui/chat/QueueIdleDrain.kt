package com.openminis.app.ui.chat

/**
 * [FIX-261127-SUBAGENT-QUEUE-ANDROID] Whether a drain of the prompt queue may
 * start now, with no agent loop running. Android's counterpart of iOS
 * `startDrainIfIdle`'s guard.
 *
 * The race it closes: a run's drainQueuedPrompts finds the queue empty and
 * returns, and only after the run's finally block does `_isStreaming` go
 * false. A prompt arriving in that window (a sub agent result, a scheduled
 * fire) still saw `_isStreaming == true`, so it was queued, and nothing looked
 * at a non-empty queue when the flag went false. It sat there until the
 * user's next send, a Stop, a compaction or a model switch. ChatViewModel now
 * asks this gate whenever `_isStreaming` goes false (and from its existing
 * cancel / compaction / model-switch kicks).
 *
 * Rules:
 *  - nothing to do with an empty queue, while a loop runs (its own drain or
 *    the next flip handles it), or while a compaction is in flight (its end
 *    kicks the drain);
 *  - one kick at a time: [tryClaim] checks and claims in one step, and the
 *    claim is held until the caller has set `_isStreaming` (or given up), so
 *    two kicks landing together never start two loops;
 *  - an AUTOMATIC kick (the flag flip) is not repeated for the same head of
 *    queue: if the previous automatic kick for that prompt left it queued, the
 *    drain could not take it, and kicking again on every flip would loop. An
 *    explicit kick (Stop, compaction done, model switch) always may try.
 */
internal class QueueIdleDrain {

    enum class Verdict { KICK, EMPTY, STREAMING, COMPACTING, IN_FLIGHT, SAME_HEAD }

    private var inFlight = false
    private var lastAutoHeadId: String? = null

    /** Checks the rules and, on [Verdict.KICK], takes the claim. */
    @Synchronized
    fun tryClaim(queue: List<QueuedPrompt>, isStreaming: Boolean, isCompacting: Boolean, auto: Boolean): Verdict {
        val head = queue.firstOrNull() ?: return Verdict.EMPTY
        if (isStreaming) return Verdict.STREAMING
        if (isCompacting) return Verdict.COMPACTING
        if (inFlight) return Verdict.IN_FLIGHT
        if (auto && head.id == lastAutoHeadId) return Verdict.SAME_HEAD
        if (auto) lastAutoHeadId = head.id
        inFlight = true
        return Verdict.KICK
    }

    /** Gives the claim back; call once the loop owns `_isStreaming`, or on giving up. */
    @Synchronized
    fun release() {
        inFlight = false
    }
}

/**
 * [FIX-261127-SUBAGENT-QUEUE-ANDROID] The prompt queue while an idle
 * compaction runs.
 *
 * Before, every send during a compaction was refused with
 * `session_compacting`; a sub agent's result was then re-sent by
 * FollowUpDelivery, polling once a second for up to five minutes, three times.
 * Now a programmatic prompt is queued and the compaction's end drains it.
 */
internal object CompactionQueuePolicy {

    /** A prompt nobody typed is queued; the user's own send (or a card answer) is still refused with a notice. */
    fun queuesDuringCompaction(headless: Boolean, userAskAnswer: Boolean): Boolean = headless && !userAskAnswer

    /**
     * After a FAILED compaction, drain only a queue made of programmatic
     * prompts: those are what the old refuse-and-retry would have delivered
     * anyway. A queue with the user's own message keeps the old rule and waits
     * (a successful compaction drains every queue, as before).
     */
    fun drainsAfterFailedCompaction(queue: List<QueuedPrompt>): Boolean =
        queue.isNotEmpty() && queue.all { it.origin == QueuedPromptOrigin.PROGRAMMATIC }
}
