package com.openminis.app.ui.chat

import com.openminis.app.agent.jobs.AgentCallback
import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.model.LLMMessage

/**
 * [T-callback-queued-reminder] Tells a running parent loop that a sub agent it
 * delegated has finished and its result is waiting in the prompt queue.
 *
 * Why: a finished `<agent_callback>` is a PROGRAMMATIC prompt. Since
 * FIX-261127-SUBAGENT-QUEUE-ANDROID it goes in at the next tool boundary
 * ([QueuedPromptBatching]); until then (a request retried, or a result that
 * lands after the boundary) the parent model cannot know a result is there.
 * This adds one `<system-reminder>` to the next model request saying so.
 *
 * Rules:
 *  - only finished sub agent callbacks still in the queue count: not scheduled
 *    fires, not user follow-ups, not progress reports, not other RPC sends;
 *  - one reminder per job ([QueuedPrompt.reminderSent]); a later reminder
 *    lists only jobs that arrived since;
 *  - the text goes into the REQUEST only. It is not written to agentHistory,
 *    not persisted and not shown;
 *  - a job is marked reminded once the request carrying it got an answer, and
 *    a retry of the same turn re-sends the same text. So a failed request
 *    neither loses the reminder nor sends a second one later.
 */
internal object QueuedCallbackReminder {

    /** One reminder: the queued prompts it covers and the text to send. */
    class Plan(val promptIds: List<String>, val text: String)

    /** Programmatic sub agent callbacks in [queue], in queue order, any kind. */
    private fun callbacks(queue: List<QueuedPrompt>): List<Pair<QueuedPrompt, AgentCallback>> =
        queue.mapNotNull { prompt ->
            if (prompt.isScheduledFire) return@mapNotNull null
            if (prompt.origin != QueuedPromptOrigin.PROGRAMMATIC) return@mapNotNull null
            val callback = AgentCallback.parse(prompt.text) ?: return@mapNotNull null
            prompt to callback
        }

    /** [PAR-261101-03] The last entry of each job, in queue order. */
    private fun newestPerJob(entries: List<Pair<QueuedPrompt, AgentCallback>>): List<Pair<QueuedPrompt, AgentCallback>> {
        val last = HashMap<String, Int>()
        entries.forEachIndexed { i, e -> last[e.second.jobId] = i }
        return entries.filterIndexed { i, e -> last[e.second.jobId] == i }
    }

    /**
     * Finished sub agent callbacks in [queue] the model has not been told
     * about. [PAR-261101-03] One per job: the newest queued one, so an older
     * copy it superseded is not listed, reminded or not (iOS a5e24bb9d).
     */
    fun pending(queue: List<QueuedPrompt>): List<Pair<QueuedPrompt, AgentCallback>> =
        newestPerJob(callbacks(queue).filter { it.second.kind == AgentCallback.Kind.FINISHED })
            .filterNot { it.first.reminderSent }

    /**
     * [FEAT-261028-04] Queued time warnings the model has not been told about.
     * Same rules as [pending]; a newer warning replaces the queued one, so it is
     * listed again.
     *
     * [PAR-261101-03] Merged by job too, and a job with a finished callback
     * queued is left out: it is over, so "extend it now" is moot. Merging is
     * per job only: one job's result never hides another job's warning.
     */
    fun pendingExpiring(queue: List<QueuedPrompt>): List<Pair<QueuedPrompt, AgentCallback>> {
        val all = callbacks(queue)
        val finished = all.filter { it.second.kind == AgentCallback.Kind.FINISHED }.mapTo(HashSet()) { it.second.jobId }
        return newestPerJob(all.filter { it.second.kind == AgentCallback.Kind.EXPIRING && it.second.jobId !in finished })
            .filterNot { it.first.reminderSent }
    }

    /** The reminder owed for [queue], or null when there is nothing new to say. */
    fun plan(queue: List<QueuedPrompt>): Plan? {
        val pending = pending(queue)
        // [FEAT-261028-04] A queued time warning rides the same reminder: the
        // parent can extend from inside its turn instead of learning about it
        // after the wrap-up has begun.
        val expiring = pendingExpiring(queue)
        if (pending.isEmpty() && expiring.isEmpty()) return null
        val parts = listOfNotNull(
            pending.takeIf { it.isNotEmpty() }?.let { p -> text(p.map { it.second }) },
            expiring.takeIf { it.isNotEmpty() }?.let { e -> expiringText(e.map { it.second }) },
        )
        return Plan((pending + expiring).map { it.first.id }, parts.joinToString("\n"))
    }

    /**
     * [FEAT-261028-04] The reminder for queued time warnings. Unlike a finished
     * result this cannot wait for the turn end: by then the sub agent may
     * already be on its wrap-up turn. Byte-identical to iOS.
     */
    fun expiringText(callbacks: List<AgentCallback>): String {
        val jobs = callbacks.joinToString("; ") {
            "${it.title.ifBlank { "Sub agent" }} (job ${it.jobId}, about ${it.timeLeft ?: "a minute"} left)"
        }
        return "<system-reminder>\n" +
            "Time warning: sub agent(s) you delegated are about to run out of their time budget: $jobs\n" +
            "\n" +
            "They keep working. If one deserves more time, call subagent_task with action=\"extend\", its job_id and minutes now, from inside this turn. If you cannot judge whether it is worth the time and tokens, ask the user with user_ask. Otherwise do nothing: when the time is up it writes its deliverable, which arrives as a finished callback.\n" +
            "\n" +
            "Don't mention this reminder to the user.\n" +
            "</system-reminder>"
    }

    fun text(callbacks: List<AgentCallback>): String {
        val jobs = callbacks.joinToString("; ") {
            "${it.title.ifBlank { "sub agent" }} (job ${it.jobId}, ${it.status})"
        }
        return "<system-reminder>\n" +
            "Background update: sub agent(s) you delegated have finished, and the result is queued for this conversation: $jobs\n" +
            "\n" +
            // [FIX-261127-SUBAGENT-QUEUE-ANDROID] A finished result now goes in
            // at the next tool boundary (QueuedPromptBatching), not only at the
            // turn end, so the model need not wrap up to receive it.
            "It has NOT been delivered to you yet. It arrives as a new message as soon as your current tool calls finish, or when your turn ends if you call no more tools. You don't need to wrap up early to get it; keep working on your task.\n" +
            "\n" +
            "Don't poll for it, re-delegate, or mention this reminder to the user.\n" +
            "</system-reminder>"
    }

    /**
     * [messages] with [text] appended to the end of the last message.
     *
     * The message keeps its shape: the text joins the last text or tool_result
     * part (the same place the empty-turn nudge uses), so a tool_result stays a
     * tool_result and no new message or role is introduced. The input list and
     * its messages are not modified.
     *
     * [PAR-261101-03] When the last message cannot carry it (an assistant turn
     * at a resumed or retried request, or no message at all) a synthetic user
     * message carries it instead. It used to return null and the request went
     * out without the reminder, so the parent never learned its sub agent's
     * result was waiting (iOS f35b69ab1). Request copy only, like the rest.
     */
    fun inject(messages: List<LLMMessage>, text: String): List<LLMMessage> {
        val tail = messages.lastOrNull()
        if (tail == null || tail.role != LLMMessage.Role.USER) {
            return messages + LLMMessage(LLMMessage.Role.USER, text)
        }
        val suffix = "\n\n$text"
        val parts = tail.contentParts
        val newTail = when (val last = parts.lastOrNull()) {
            null -> tail.copy(content = tail.content + suffix)
            is AgentContentPart.Text -> tail.copy(contentParts = parts.dropLast(1) + AgentContentPart.Text(last.text + suffix))
            is AgentContentPart.ToolResult -> tail.copy(contentParts = parts.dropLast(1) + last.copy(content = last.content + suffix))
            else -> tail.copy(contentParts = parts + AgentContentPart.Text(text))
        }
        return messages.dropLast(1) + newTail
    }

    /** [queue] with the prompts of [plan] marked as reminded. */
    fun markSent(queue: List<QueuedPrompt>, plan: Plan): List<QueuedPrompt> {
        val ids = plan.promptIds.toSet()
        return queue.map { if (it.id in ids && !it.reminderSent) it.copy(reminderSent = true) else it }
    }
}
