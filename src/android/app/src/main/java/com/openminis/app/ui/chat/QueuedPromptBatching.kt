package com.openminis.app.ui.chat

import com.openminis.app.agent.jobs.AgentCallback

/**
 * [T-scheduled-preemptive-insert] Which queued prompts go out together, and
 * when.
 *
 * Two delivery points exist. The TOOL BOUNDARY — a turn's tool calls have all
 * finished and their results are in history, the next model request has not
 * been made — is where a prompt can be slipped into a running loop without
 * cutting any tool short. The DRAIN runs once the loop has converged (and
 * after a Stop).
 *
 * The rules, and why:
 *  - A scheduled fire always travels ALONE. It carries its own envelope and
 *    possibly its own prefilled tool call; merged with other prompts it
 *    became one message holding several unrelated triggers, and a prefill
 *    had no single turn to belong to.
 *  - At the tool boundary, in this order of priority
 *    ([FIX-261127-SUBAGENT-QUEUE-ANDROID], option 1+, same order as iOS and
 *    Windows):
 *      1. the user's own follow-up: it takes every queued finished /
 *         interrupted sub agent result with it, in queue order, so a result
 *         queued next to it goes in in the same message instead of being
 *         overtaken;
 *      2. finished / interrupted sub agent callbacks: all of them, merged into
 *         one message. Before, a result waited for the whole parent turn to
 *         end, often minutes behind a long tool chain;
 *      3. one scheduled fire.
 *    Everything else (progress reports and time warnings, RPC / CLI sends)
 *    keeps waiting for the drain, as [QueuedPromptOrigin] describes.
 *    [FIX-261127-ANDROID-ALIGN] Exactly iOS `QueueDeliveryPlanner.take(.toolGap)`
 *    and Windows `plan_at`: the user's batch used to take every non-scheduled
 *    prompt, and a results batch used to take the same jobs' progress too.
 *  - One scheduled fire per boundary. Several pending fires are delivered one
 *    boundary (or drain round) at a time, oldest first, so the original task
 *    still gets a model turn between them.
 *  - Non-scheduled prompts keep their old behaviour at the drain: merged into
 *    one message.
 */
internal object QueuedPromptBatching {

    /** What a tool-boundary batch is, which decides the note it carries. */
    enum class InsertKind { NONE, USER, CALLBACKS, SCHEDULED }

    /** The sub agent callback [prompt] carries, if it is a programmatic one. */
    private fun callbackOf(prompt: QueuedPrompt): AgentCallback? {
        if (prompt.isScheduledFire || prompt.origin != QueuedPromptOrigin.PROGRAMMATIC) return null
        return AgentCallback.parse(prompt.text)
    }

    /** A finished or interrupted sub agent callback: the result of a run that is over. */
    fun isResultCallback(prompt: QueuedPrompt): Boolean = when (callbackOf(prompt)?.kind) {
        AgentCallback.Kind.FINISHED, AgentCallback.Kind.INTERRUPTED -> true
        else -> false
    }

    /** The user's own follow-up (a scheduled fire never is one). */
    private fun isUserFollowUp(prompt: QueuedPrompt): Boolean =
        !prompt.isScheduledFire && prompt.origin == QueuedPromptOrigin.USER

    /** What to slip in at a tool boundary; empty = nothing may go in now. */
    fun nextInsertBatch(queue: List<QueuedPrompt>): List<QueuedPrompt> {
        // 1. The user's follow-up, with every queued sub agent result, in
        //    queue order.
        if (queue.any(::isUserFollowUp)) {
            return queue.filter { isUserFollowUp(it) || isResultCallback(it) }
        }
        // 2. Every finished / interrupted sub agent result, merged.
        val results = queue.filter(::isResultCallback)
        if (results.isNotEmpty()) return results
        // 3. One scheduled fire, oldest first.
        return queue.firstOrNull { it.isScheduledFire }?.let { listOf(it) } ?: emptyList()
    }

    /** Which of the three tool-boundary kinds [batch] is. */
    fun insertKind(batch: List<QueuedPrompt>): InsertKind = when {
        batch.isEmpty() -> InsertKind.NONE
        batch.size == 1 && batch[0].isScheduledFire -> InsertKind.SCHEDULED
        batch.any { it.origin == QueuedPromptOrigin.USER } -> InsertKind.USER
        else -> InsertKind.CALLBACKS
    }

    /**
     * What the drain sends as its next turn; empty = the queue is empty.
     *
     * [FIX-261127-SUBAGENT-QUEUE-ANDROID] Same priority as the tool boundary:
     * a user follow-up or a finished sub agent result goes before a scheduled
     * fire that queued ahead of it, so the fire cannot push it back by a whole
     * turn. Otherwise a fire at the head of the queue goes first, alone.
     */
    fun nextDrainBatch(queue: List<QueuedPrompt>): List<QueuedPrompt> {
        val first = queue.firstOrNull() ?: return emptyList()
        val priorityWaiting = queue.any {
            !it.isScheduledFire && (it.origin == QueuedPromptOrigin.USER || isResultCallback(it))
        }
        return if (first.isScheduledFire && !priorityWaiting) listOf(first) else queue.filterNot { it.isScheduledFire }
    }

    /**
     * Ids of queued fires a new fire of [taskId] replaces. Two undelivered
     * fires of the same task would run the same check twice in a row; the
     * newer one has the fresher prefilled output, so it wins. Fires of
     * different tasks never replace each other.
     */
    fun supersededBy(queue: List<QueuedPrompt>, taskId: String): List<String> =
        queue.filter { it.scheduledTaskId == taskId }.map { it.id }
}
