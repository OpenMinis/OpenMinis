package com.openminis.app.agent.jobs

/**
 * [PAR-261101-03] What to do when the parent declined a sub agent's callback.
 * Port of iOS FollowUpRetry (fb2f40c2b). The result is the only copy of what
 * the sub agent did, so a decline that can clear by itself is retried instead
 * of dropped:
 *  - `session_compacting`: wait until the parent's compaction ends, then
 *    deliver, at most [MAX_COMPACTION_WAITS] times;
 *  - `enqueue_declined`, `context_near_capacity` (Android's name for iOS's
 *    `context_exhausted`): try again after 2 s, 5 s, 15 s;
 *  - anything else (an empty prompt, no provider, an unknown reason) cannot
 *    succeed on a retry: give up, as before.
 */
internal sealed interface FollowUpRetry {
    object WaitForCompaction : FollowUpRetry
    data class After(val delayMs: Long) : FollowUpRetry
    object GiveUp : FollowUpRetry

    companion object {
        val BACKOFF_MS = listOf(2_000L, 5_000L, 15_000L)
        const val MAX_COMPACTION_WAITS = 3
        const val COMPACTION_POLL_MS = 1_000L
        const val COMPACTION_WAIT_LIMIT_MS = 300_000L

        fun next(reason: String?, attempt: Int): FollowUpRetry = when (reason) {
            "session_compacting" -> if (attempt < MAX_COMPACTION_WAITS) WaitForCompaction else GiveUp
            "enqueue_declined", "context_near_capacity" ->
                BACKOFF_MS.getOrNull(attempt)?.let { After(it) } ?: GiveUp
            else -> GiveUp
        }
    }
}

/**
 * [PAR-261101-03] Delivers one sub agent callback to its parent, retrying per
 * [FollowUpRetry]. Every attempt re-checks that the parent exists and was not
 * stopped by the user: an attempt can come many seconds after the first. The
 * retry lives in this process, so a process death ends it, as it ends the
 * sub agent run itself.
 */
internal class FollowUpDelivery(
    private val port: Port,
    private val sleep: suspend (Long) -> Unit = { kotlinx.coroutines.delay(it) },
) {
    interface Port {
        suspend fun parentExists(): Boolean
        fun parentMuted(): Boolean
        /** One submission: status "Running", "Queued", "Rejected" or "Error", and its detail. */
        suspend fun submit(): Pair<String, String?>
        suspend fun parentCompacting(): Boolean
        fun record(delivery: SubAgentTermination.Delivery, detail: String? = null)
        fun log(line: String)
    }

    suspend fun run() {
        var attempt = 0
        while (true) {
            if (!port.parentExists()) {
                port.log("dropped - parent no longer exists")
                port.record(SubAgentTermination.Delivery.FAILED, "parent session no longer exists")
                return
            }
            if (port.parentMuted()) {
                port.log("dropped - parent was stopped by the user")
                port.record(SubAgentTermination.Delivery.FAILED, "parent was stopped by the user")
                return
            }
            val (status, detail) = port.submit()
            port.log("outcome=$status attempt=$attempt")
            when (status) {
                "Running" -> return port.record(SubAgentTermination.Delivery.DELIVERED)
                "Queued" -> return port.record(SubAgentTermination.Delivery.QUEUED, "waiting behind the parent's running turn")
            }
            val reason = detail.takeIf { status == "Rejected" }
            when (val next = FollowUpRetry.next(reason, attempt)) {
                FollowUpRetry.WaitForCompaction -> {
                    port.record(SubAgentTermination.Delivery.QUEUED, "waiting for the parent to finish compacting")
                    port.log("parent compacting - delivering once it finishes")
                    var waited = 0L
                    while (port.parentCompacting() && waited < FollowUpRetry.COMPACTION_WAIT_LIMIT_MS) {
                        sleep(FollowUpRetry.COMPACTION_POLL_MS)
                        waited += FollowUpRetry.COMPACTION_POLL_MS
                    }
                }
                is FollowUpRetry.After -> {
                    val seconds = next.delayMs / 1000
                    port.record(SubAgentTermination.Delivery.QUEUED, "parent declined ($reason), retrying in ${seconds}s")
                    port.log("rejected ($reason) - retry ${attempt + 1} in ${seconds}s")
                    sleep(next.delayMs)
                }
                FollowUpRetry.GiveUp -> {
                    port.log("giving up after ${attempt + 1} attempt(s): $status $detail")
                    port.record(SubAgentTermination.Delivery.FAILED, listOfNotNull(status, detail).joinToString(": "))
                    return
                }
            }
            attempt++
        }
    }
}
