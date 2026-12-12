package com.openminis.app.agent.jobs

import org.json.JSONObject

/**
 * [FIX-261102-14] `subagent_task action=resume` for a run the clock ended. The
 * same child goes on with its context instead of the work being delegated
 * again. Same rules and wording as Windows d4a85c719 (FIX-261102-08).
 *
 * Budget: what a child has had in all its runs, extensions included, counts
 * towards [SubAgentBudgetClock.MAX_TOTAL_MINUTES]. A resume with no `minutes`
 * gets its original budget or what is left, whichever is less. There is no limit
 * on how many times a run is sent on; the total is the limit.
 *
 * A tool that ignored the stop does not hold the result back, but its session
 * stays busy, so a resume is refused until the turn has really ended.
 *
 * [FEAT-261102-05] A child that answered can be given more to do, with the same
 * rules as iOS 5876e1c8b. A result never changes: a run going on leaves the
 * parent's history, row and card as they were, and its own result arrives as a
 * finished callback.
 */
object SubAgentResume {

    data class Ask(val message: String? = null, val minutes: Int? = null) {
        companion object {
            fun fromArgs(o: JSONObject): Ask = Ask(
                message = o.optString("message", "").trim().ifEmpty { null },
                minutes = when (val raw = o.opt("minutes")) {
                    is Number -> raw.toInt()
                    is String -> raw.trim().toIntOrNull()
                    else -> null
                },
            )
        }
    }

    sealed class Plan {
        /**
         * @property continuing Sent on, not restarted after a kill.
         * @property followUp It answered and is given more to do.
         * @property priorMinutes What the runs before this one had.
         * @property leftAfter What stays open of the total once this run has its budget.
         */
        data class Start(
            val minutes: Int,
            val continuing: Boolean,
            val priorMinutes: Int,
            val leftAfter: Int,
            val followUp: Boolean = false,
        ) : Plan()
        data class Refused(val reason: String, val detail: String) : Plan()
    }

    /** The clock ended [t]'s last run. A record from before the flag says so by its reason. */
    fun endedByTime(t: SubAgentTermination): Boolean =
        t.timeBudgetEnded || t.reason == SubAgentTermination.Reason.TIMEOUT

    /**
     * [FEAT-261102-05] [record]'s run answered inside its time. A child with no
     * record (older, or dropped from the store) says so on its card. A card
     * still `running` means the answer never reached the parent: that is a lost
     * run, whatever the record says.
     */
    fun answered(record: SubAgentTermination?, cardStatus: String?): Boolean = when {
        cardStatus == "running" -> false
        record == null -> cardStatus == "completed"
        endedByTime(record) -> false
        else -> record.reason == SubAgentTermination.Reason.COMPLETED
    }

    /** [FEAT-261102-05] Whole minutes, rounded up, and never none. */
    fun minutesUsed(ms: Long): Int = maxOf(1, ((ms.coerceAtLeast(0) + 59_999) / 60_000).toInt())

    /**
     * [FEAT-261102-05] Minutes left for a finished child with no record: the
     * time its card reports, else what it was given.
     */
    fun minutesLeftWithoutRecord(elapsedSeconds: Int?, budget: Int?): Int {
        val used = elapsedSeconds?.let { minutesUsed(it * 1000L) } ?: budget ?: HelperRunner.DEFAULT_MINUTES
        return (SubAgentBudgetClock.MAX_TOTAL_MINUTES - used).coerceAtLeast(0)
    }

    /**
     * [FEAT-261102-05] This card holds an answer or a run the clock ended, which
     * a run going on must not replace. A stopped or failed run's card keeps
     * being replaced by what follows it.
     */
    fun holdsFinalResult(card: JSONObject): Boolean =
        card.optString("status") in setOf("completed", "timeout", HelperRunner.NO_DELIVERABLE) ||
            card.optBoolean("time_budget_ended", false)

    fun plan(
        record: SubAgentTermination?,
        ask: Ask,
        delegatedMinutes: Int?,
        occupied: Boolean,
        running: Boolean,
        /** [FEAT-261102-05] Status and elapsed time on the child's card. */
        cardStatus: String? = null,
        cardElapsedSeconds: Int? = null,
    ): Plan {
        if (running) return Plan.Refused("already_running", "It is running; its result arrives as a finished callback.")
        if (occupied) {
            return Plan.Refused("still_stopping", "It is still stopping a command from its last run; try again in a moment.")
        }
        val cap = SubAgentBudgetClock.MAX_TOTAL_MINUTES
        val asked = ask.minutes?.coerceIn(1, HelperRunner.MAX_MINUTES)
        val minutes = (asked ?: record?.budgetMinutes ?: delegatedMinutes ?: HelperRunner.DEFAULT_MINUTES)
            .coerceIn(1, HelperRunner.MAX_MINUTES)
        val followUp = answered(record, cardStatus)
        if (followUp && ask.message == null) {
            return Plan.Refused("message_required", "It already finished and its result stands; say what it should do next in `message`.")
        }
        val timedOut = record != null && endedByTime(record)
        if (!timedOut && !followUp) return Plan.Start(minutes, false, record?.spentMinutes ?: 0, 0)
        val left = record?.minutesLeft() ?: minutesLeftWithoutRecord(cardElapsedSeconds, delegatedMinutes)
        if (left == 0) {
            return Plan.Refused("budget_used_up", "Its $cap min total budget is used up; delegate what is left as a new task.")
        }
        if (asked != null && asked > left) {
            return Plan.Refused("over_budget", "Only $left min of its $cap min total budget are left; ask for at most that.")
        }
        val granted = minOf(minutes, left)
        return Plan.Start(granted, true, cap - left, left - granted, followUp)
    }

    /** The child's first message of the run, or null for the plain interrupted notice. */
    fun firstMessage(plan: Plan.Start, ask: Ask): String = when {
        plan.followUp -> followUpNotice(ask.message.orEmpty(), plan.minutes)
        plan.continuing -> continueNotice(ask.message, plan.minutes)
        ask.message != null -> HelperRunner.resumeNotice() + "\n" + ask.message
        else -> HelperRunner.resumeNotice()
    }

    /** The parent's way on from a run the clock ended. */
    fun continueAdvice(t: SubAgentTermination): String {
        val left = t.minutesLeft()
        if (left == 0) {
            return "It timed out and cannot be continued: its ${SubAgentBudgetClock.MAX_TOTAL_MINUTES} min total budget is used up. Delegate what is left as a new, narrower task."
        }
        return "It timed out and can be continued: call subagent_task with action=\"resume\", child_session_id=\"${t.sessionId}\", message (what to do next) and optionally minutes (up to $left left of its total budget). The same sub agent goes on with all its context. Do not delegate the same work again from scratch."
    }

    /** The child's first message when the parent sends it on after its time ran out. */
    fun continueNotice(message: String?, minutes: Int): String {
        val head = "[The delegating agent received what you had when your time ran out and is sending you on, with a new time budget of $minutes min. Your tools are available again and the tool results above stand. A command you were running when the time ran out may have been stopped part way: check before relying on it or repeating anything with side effects.]"
        val next = message?.trim()?.ifEmpty { null }
            ?: "Continue the task from where you stopped, then finish with the complete deliverable."
        return "$head\n$next"
    }

    /**
     * [FEAT-261102-05] The child's first message when the parent gives it more
     * to do after it answered. Its last run ended cleanly, so nothing was cut
     * part way, but what it had open may have gone with that run.
     */
    fun followUpNotice(message: String, minutes: Int): String =
        "[The delegating agent read the result you finished with and is sending you on, with a new time budget of $minutes min. " +
            "Your tools are available again and the tool results above stand. Browser tabs and shell processes from your last run may be gone: " +
            "reopen or re-run what you need rather than assume they are still open.]\n" + message.trim()

    /** Result of sending a run on: same child, a new job. */
    fun continuedJson(jobId: String, childSessionId: String, minutes: Int, left: Int): String = JSONObject()
        .put("ok", true)
        .put("status", "continued")
        .put("job_id", jobId)
        .put("child_session_id", childSessionId)
        .put("budget_minutes", minutes)
        .put("total_minutes_left", left)
        .put("detail", "The same sub agent goes on with all its context. Its result arrives as a finished callback, under this new job_id.")
        .toString()

    /** Why a late extend is refused, and the way on. */
    fun lateExtendDetail(childSessionId: String, record: SubAgentTermination?): String {
        val head = "Too late to extend: its time budget ran out and the run was cut off; what it had is in its result."
        if (record != null && record.minutesLeft() == 0) return "$head ${continueAdvice(record)}"
        return "$head To go on with the same sub agent, call subagent_task with action=\"resume\" and child_session_id=\"$childSessionId\"."
    }
}
