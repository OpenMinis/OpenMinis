package com.openminis.app.scheduled

import com.openminis.app.debug.HeadlessChatRunner

/**
 * [FEAT-261111-05] What `minis-scheduled result` reports for a task's most
 * recent fire (ref OpenMinis/OpenMinis#514). Pure, so the rules are
 * unit-tested without a database.
 *
 * Status:
 *  - `not_fired`: no fire recorded yet;
 *  - `running`: the fire started and its turn has not ended;
 *  - `done` / `failed`: the turn ended (failed = Timeout / Rejected / Error,
 *    with a short `error`); a fire whose start was recorded but which is no
 *    longer running in this process (the app was restarted mid-run) is
 *    `failed` with error `interrupted`, never a `running` that never ends;
 *  - `disabled`: the task is disabled and has never fired. A disabled task
 *    that has a result reports that result, plus `disabled: true`.
 */
internal object ScheduledResult {

    const val NOT_FIRED = "not_fired"
    const val RUNNING = "running"
    const val DONE = ScheduledLastRun.DONE
    const val FAILED = ScheduledLastRun.FAILED
    const val DISABLED = "disabled"
    const val INTERRUPTED = "interrupted"

    /** Safety cap on the `text` the command prints. */
    const val TEXT_CAP_BYTES = 256 * 1024

    data class State(
        val status: String,
        val sessionId: String? = null,
        val firedAt: Long? = null,
        val finishedAt: Long? = null,
        val error: String? = null,
    ) {
        /** A fire exists (running or ended). */
        val hasRun: Boolean get() = status == RUNNING || status == DONE || status == FAILED
    }

    /**
     * @param liveRunning a fire of this task is being run right now in this
     *   process ([ScheduledSessionHold.runningTaskIds])
     */
    fun state(task: ScheduledTask, liveRunning: Boolean): State {
        val run = runState(task, liveRunning)
        if (!task.enabled && !run.hasRun) return State(DISABLED)
        return run
    }

    private fun runState(task: ScheduledTask, liveRunning: Boolean): State {
        val last = task.lastRun
        if (last != null) {
            if (last.status == null) {
                return if (liveRunning) {
                    State(RUNNING, last.sessionId, last.startedAt)
                } else {
                    State(FAILED, last.sessionId, last.startedAt, error = INTERRUPTED)
                }
            }
            return State(last.status, last.sessionId, last.startedAt, last.finishedAt, last.error)
        }
        // Fired before lastRun was recorded: the run history still says
        // whether it worked, but not when it ended or why it failed.
        val hist = task.runHistory.firstOrNull()
        if (hist != null) {
            return State(
                if (hist.ok) DONE else FAILED,
                hist.sessionId ?: task.lastResultSessionId,
                hist.firedAt,
                error = if (hist.ok) null else "unknown",
            )
        }
        if (task.lastFiredAt != null) {
            return State(DONE, task.lastResultSessionId, task.lastFiredAt)
        }
        return State(NOT_FIRED)
    }

    /**
     * The full answer of the fire that started at [firedAt], from the
     * session's rows ((role, partsJson), transcript order). The fire is found
     * by its envelope (`<scheduled_task id=… fired=…>`); the answer is
     * [HeadlessChatRunner.fireReplyAfter]'s. A rerun sends no envelope: its
     * answer is the session's last assistant text. Null when there is none.
     */
    fun fireText(
        rows: List<Pair<String, String>>,
        taskId: String,
        firedAt: Long?,
        rerun: Boolean,
    ): String? {
        if (rerun) {
            return rows.asReversed().asSequence()
                .filter { it.first == "assistant" }
                .mapNotNull { HeadlessChatRunner.extractText(it.second)?.takeIf { t -> t.isNotBlank() } }
                .firstOrNull()
        }
        var byTask = -1
        var exact = -1
        for (i in rows.indices) {
            if (rows[i].first != "user") continue
            val marker = HeadlessChatRunner.extractText(rows[i].second)?.let { ScheduledTaskMarker.parse(it) } ?: continue
            if (marker.taskId != taskId) continue
            byTask = i
            if (firedAt != null && marker.firedAtMs == firedAt) exact = i
        }
        // An envelope without `fired` (or one rewritten without it) falls back
        // to the task's last envelope in this session.
        val idx = if (exact >= 0) exact else byTask
        if (idx < 0) return null
        return HeadlessChatRunner.fireReplyAfter(rows, idx)
    }

    /** [text] cut to at most [capBytes] UTF-8 bytes on a character boundary, and whether it was cut. */
    fun capUtf8(text: String, capBytes: Int = TEXT_CAP_BYTES): Pair<String, Boolean> {
        val bytes = text.toByteArray(Charsets.UTF_8)
        if (bytes.size <= capBytes) return text to false
        var end = capBytes
        // Step back over UTF-8 continuation bytes (10xxxxxx).
        while (end > 0 && (bytes[end].toInt() and 0xC0) == 0x80) end--
        return String(bytes, 0, end, Charsets.UTF_8) to true
    }
}
