package com.openminis.app.service

/**
 * [FIX-261129-04] Backstop on [AgentForegroundService]'s wake lock: it is let
 * go after [NO_PROGRESS_CAP_MS] without REAL progress, and taken again at the
 * next progress.
 *
 * The lock is still taken in onCreate and released in onDestroy - this does
 * not change when the service runs, what it holds the process at, or the
 * session sets. It only stops a service that is up with nothing happening
 * (a stale id in activeSessions, field report: 15 h with no suspend) from
 * keeping the CPU awake indefinitely.
 *
 * Progress means something actually moved: a stream chunk, a tool starting or
 * finishing, a thinking-phase edge, a run starting, a line of shell output
 * ([SessionActivityTracker.noteProgress]). It is deliberately NOT "activeSessions
 * is non-empty": a stale id is exactly an active entry with nothing behind it,
 * and renewing on it would renew forever.
 *
 * 45 minutes is above the longest silent stretch a real run has: a shell
 * command is capped at 30 minutes (ShellTimeoutPolicy.LONG_RUNNING_TIMEOUT_MS)
 * and is bracketed by tool start / finish, and an LLM read times out after at
 * most 10 minutes. The lock goes within one tick ([TICK_MS]) after the window.
 *
 * [FIX-261210-04] With NOTHING running - no active session and no tool in
 * flight, i.e. the service is up only for presence (a chat left open), a chat
 * waiting on its scheduled task, or a completion capsule - the window is
 * [IDLE_GRACE_MS] instead: measured on a Pixel 4a, a finished chat left open
 * behind the lock screen kept the CPU awake for 49 min 32 s. Nothing in those
 * states needs the CPU: a scheduled fire arrives by an RTC_WAKEUP alarm and
 * counts as progress, which takes the lock back. The 45-minute window still
 * applies whenever a session is active, so a stale id behaves as before.
 *
 * [hold] takes or refreshes the lock (acquire with [HARD_TIMEOUT_MS]: on a
 * non-reference-counted lock a second acquire restarts the timeout); [drop]
 * releases it. Pure apart from those two, clock injected, for tests.
 */
internal class WakeLockProgressCap(
    private val hold: () -> Unit,
    private val drop: () -> Unit,
) {
    enum class Action { NONE, REFRESHED, RELEASED, REACQUIRED }

    private val lock = Any()
    private var released = false
    private var lastRefreshAtMs = 0L

    val isReleased: Boolean get() = synchronized(lock) { released }

    /** The service took the lock at [nowMs] (onCreate). */
    fun started(nowMs: Long) = synchronized(lock) {
        released = false
        lastRefreshAtMs = nowMs
    }

    /**
     * The periodic check. [lastProgressMs] is the later of the last progress
     * and the service start (a fresh service gets the full window).
     * [working] is whether anything is running right now; without it the
     * window is the short [IDLE_GRACE_MS].
     */
    fun tick(nowMs: Long, lastProgressMs: Long, working: Boolean = true): Action = synchronized(lock) {
        val idle = nowMs - lastProgressMs
        val window = windowMs(working)
        when {
            released && idle < window -> {
                // Progress came in without reaching onProgress (a race with
                // the release): take the lock back here.
                hold(); released = false; lastRefreshAtMs = nowMs
                Action.REACQUIRED
            }
            released -> Action.NONE
            idle >= window -> {
                drop(); released = true
                Action.RELEASED
            }
            lastProgressMs > lastRefreshAtMs -> {
                // Progress since the last refresh: push the hard timeout out.
                hold(); lastRefreshAtMs = nowMs
                Action.REFRESHED
            }
            else -> Action.NONE
        }
    }

    /** Real progress at [nowMs]: take the lock back if the cap let it go. */
    fun onProgress(nowMs: Long): Action = synchronized(lock) {
        if (!released) return Action.NONE
        hold(); released = false; lastRefreshAtMs = nowMs
        Action.REACQUIRED
    }

    companion object {
        const val NO_PROGRESS_CAP_MS = 45L * 60 * 1000

        /** [FIX-261210-04] The window while nothing is running. */
        const val IDLE_GRACE_MS = 2L * 60 * 1000

        /** [FIX-261210-04] 30 s (was 5 min), so the idle grace is not overshot by minutes. */
        const val TICK_MS = 30L * 1000

        fun windowMs(working: Boolean): Long = if (working) NO_PROGRESS_CAP_MS else IDLE_GRACE_MS
        const val HARD_TIMEOUT_MS = 4L * 60 * 60 * 1000
    }
}
