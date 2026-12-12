package com.openminis.app.accessibility

import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.conflate

/**
 * Restores the service on its own when the user's switch allows it. Purely
 * event-driven: it reacts to the service state, the unlock, and the switch, and
 * nothing else wakes it, so a repair that gave up stays given up until one of
 * those changes.
 *
 * Runs one thing at a time. A repair takes our own entry out of the list, which
 * changes the state it is watching; those changes wait in the conflated flow
 * instead of cancelling the repair halfway.
 */
internal class KeepOnlineWatchdog(
    private val state: StateFlow<A11yServiceState>,
    private val unlocked: StateFlow<Boolean>,
    private val switchOn: StateFlow<Boolean>,
    private val allowed: () -> Boolean,
    private val repair: suspend () -> Unit,
) {
    suspend fun watch() {
        combine(state, unlocked, switchOn) { _, _, _ -> }.conflate().collect {
            if (!shouldAct()) return@collect
            // The framework often reconnects by itself within moments.
            delay(GRACE_MS)
            if (shouldAct()) repair()
        }
    }

    private fun shouldAct(): Boolean =
        state.value != A11yServiceState.ON && unlocked.value && switchOn.value && allowed()

    companion object {
        const val GRACE_MS = 3_000L
    }
}

/**
 * How often unattended repairs may run. A failure stops them for [WINDOW_MS],
 * and so does a second run inside that window, which means the service keeps
 * dying right after being restored. Times are wall-clock so the limit survives
 * a crash loop's process restarts.
 */
internal object AutoRepairLimit {

    const val WINDOW_MS = 10 * 60_000L

    /** The time before which no further run may start, or 0. */
    fun blockedUntil(nowMs: Long, lastRunAtMs: Long, succeeded: Boolean): Long =
        if (!succeeded || nowMs - lastRunAtMs in 0 until WINDOW_MS) nowMs + WINDOW_MS else 0L

    /** A block further away than the window means the clock moved back; ignore it. */
    fun isBlocked(nowMs: Long, blockedUntilMs: Long): Boolean =
        nowMs < blockedUntilMs && blockedUntilMs - nowMs <= WINDOW_MS
}
