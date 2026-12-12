package com.openminis.app.agent.jobs

/**
 * [FEAT-261028-04] A sub agent run's wall-clock budget, as a value the runner
 * ticks about once a second. Port of iOS `SubAgentBudgetClock`
 * (Agent/Jobs/SubAgentTermination.swift), same rules and numbers.
 *
 * The budget used to be a fixed number at each use site (a compare in the wait
 * loop, one `withTimeoutOrNull(minutes)` in background mode), so nothing could
 * move it, and a wait-to-background conversion started a fresh full budget.
 * Held on the [AgentJob], it lets the parent extend a run and a conversion keep
 * the clock it already had:
 *
 *  - shortly before the deadline: [Action.WARN], once per deadline;
 *  - at the deadline: [Action.ASK_WRAP_UP] (one tool-less turn for the deliverable);
 *  - 20 s into the wrap-up: [Action.STOP_TOOL], for a child stuck in a tool. A
 *    child still waiting on a model call that began before the deadline is cut
 *    here too ([cutsModelWait], [FIX-261102-12]);
 *  - 90 s into the wrap-up: [Action.CANCEL].
 *
 * [extend] works up to the cut, including inside the wrap-up grace: it pulls
 * the run back to running and arms the warning again for the new deadline.
 * [markCut] and [extend] are serialised, so a tick that loses the race to an
 * extension does not cut, and an extension after the cut is refused.
 * Not thread-safe on its own; the owner serialises access (see [AgentJob]).
 */
class SubAgentBudgetClock(
    val initialMinutes: Int,
    val startedAtMs: Long,
    /** [FIX-261102-14] What the same child had in the runs before this one. */
    val priorMinutes: Int = 0,
) {
    enum class Action { NONE, WARN, ASK_WRAP_UP, STOP_TOOL, CANCEL }

    enum class ExtendError(val wire: String) {
        INVALID_MINUTES("invalid_minutes"),
        BUDGET_CAP("budget_cap"),
        EXTENSION_CAP("extension_cap"),
        /** [FIX-261102-12] The run was stopped for time. */
        TIMED_OUT("timed_out"),
    }

    var extendedMinutes = 0
        private set
    var extensions = 0
        private set
    /** Start of the stretch that ends at [deadlineMs]; the warning lead is a share of it. */
    var segmentStartMs = startedAtMs
        private set
    var deadlineMs = startedAtMs + initialMinutes * 60_000L
        private set
    /** The deadline the warning was sent for; a new deadline warns again. */
    private var warnedFor: Long? = null
    var wrapUpAskedAtMs: Long? = null
        private set
    private var toolStopped = false
    /** [FIX-261102-12] The run was stopped for time; nothing can bring it back. */
    var isCut = false
        private set

    val totalMinutes: Int get() = initialMinutes + extendedMinutes
    /** [FIX-261102-14] This run's budget plus the runs before it. */
    val lifetimeMinutes: Int get() = priorMinutes + totalMinutes
    val isWrappingUp: Boolean get() = wrapUpAskedAtMs != null

    fun timeLeftMs(nowMs: Long): Long = (deadlineMs - nowMs).coerceAtLeast(0)

    val warnLeadMs: Long get() = warnLeadMs(deadlineMs - segmentStartMs)

    @Synchronized fun tick(nowMs: Long): Action {
        val asked = wrapUpAskedAtMs
        if (asked != null) {
            val waited = nowMs - asked
            if (waited >= WRAP_UP_GRACE_MS) return Action.CANCEL
            if (waited >= WRAP_UP_TOOL_PATIENCE_MS && !toolStopped) {
                toolStopped = true
                return Action.STOP_TOOL
            }
            return Action.NONE
        }
        if (nowMs >= deadlineMs) {
            wrapUpAskedAtMs = nowMs
            return Action.ASK_WRAP_UP
        }
        if (warnedFor != deadlineMs && deadlineMs - nowMs <= warnLeadMs) {
            warnedFor = deadlineMs
            return Action.WARN
        }
        return Action.NONE
    }

    /**
     * Add [minutes] to the budget. Inside the wrap-up grace (deadline passed)
     * the new stretch counts from now, so the grace already spent is not taken
     * out of it. Returns the new deadline, or the reason it was refused.
     */
    @Synchronized fun extend(minutes: Int, nowMs: Long): Result {
        if (isCut) return Result.Refused(ExtendError.TIMED_OUT)
        if (minutes !in 1..MAX_EXTEND_MINUTES) return Result.Refused(ExtendError.INVALID_MINUTES)
        if (extensions >= MAX_EXTENSIONS) return Result.Refused(ExtendError.EXTENSION_CAP)
        if (lifetimeMinutes + minutes > MAX_TOTAL_MINUTES) return Result.Refused(ExtendError.BUDGET_CAP)
        extensions += 1
        extendedMinutes += minutes
        val base = maxOf(deadlineMs, nowMs)
        segmentStartMs = nowMs
        deadlineMs = base + minutes * 60_000L
        wrapUpAskedAtMs = null
        toolStopped = false
        return Result.Extended(deadlineMs)
    }

    /**
     * [FIX-261102-12] The watcher is about to stop the run. False when an
     * extension got in after the tick that asked for this: the run goes on.
     */
    @Synchronized fun markCut(): Boolean {
        if (wrapUpAskedAtMs == null) return false
        isCut = true
        return true
    }

    sealed class Result {
        data class Extended(val deadlineMs: Long) : Result()
        data class Refused(val error: ExtendError) : Result()
    }

    /** Minutes the parent may still add. */
    val extendableMinutes: Int
        get() = if (extensions >= MAX_EXTENSIONS) 0 else minOf(MAX_EXTEND_MINUTES, (MAX_TOTAL_MINUTES - lifetimeMinutes).coerceAtLeast(0))

    companion object {
        const val MAX_TOTAL_MINUTES = 60
        const val MAX_EXTENSIONS = 5
        const val MAX_EXTEND_MINUTES = 30
        const val WRAP_UP_GRACE_MS = 90_000L
        const val WRAP_UP_TOOL_PATIENCE_MS = 20_000L
        const val WARN_LEAD_MIN_MS = 15_000L
        const val WARN_LEAD_MAX_MS = 60_000L

        /** About a minute; a fifth of a short stretch, never under 15 s. */
        fun warnLeadMs(segmentMs: Long): Long = (segmentMs / 5).coerceIn(WARN_LEAD_MIN_MS, WARN_LEAD_MAX_MS)

        /**
         * [FIX-261102-12] At [Action.STOP_TOOL]: the child is still waiting on a
         * model call from before the deadline, which may think for longer than
         * the grace and return a tool call on top. Stop waiting. The wrap-up
         * turn itself is not such a call: it has the whole grace.
         */
        fun cutsModelWait(action: Action, awaitingModel: Boolean): Boolean =
            action == Action.STOP_TOOL && awaitingModel

        /**
         * [FIX-261102-12] A tool call that comes back after the deadline is not
         * started; an extension that has not reached the loop yet lifts this.
         */
        fun skipsTool(wrapUpRequested: Boolean, wrapUpRevoked: Boolean): Boolean =
            wrapUpRequested && !wrapUpRevoked

        /** "45s" / "1m05s". */
        fun clock(ms: Long): String {
            val s = ((ms.coerceAtLeast(0) + 500) / 1000).toInt()
            return if (s >= 60) "${s / 60}m${String.format(java.util.Locale.US, "%02d", s % 60)}s" else "${s}s"
        }
    }
}
