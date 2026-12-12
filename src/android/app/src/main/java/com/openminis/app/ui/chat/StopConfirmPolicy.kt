package com.openminis.app.ui.chat

/**
 * [T-stop-confirm] What a tap on the composer's stop button does. Mirrors iOS
 * `StopConfirmPolicy` (ChatSendButton.swift) so both platforms ask the same
 * way. Only that button asks: programmatic cancels (debug RPC
 * chat.session.cancel, shortcuts, scheduled and sub-agent internals, a sub
 * agent card's Stop, New Chat's own "stop and start new" dialog, cancelling a
 * queued prompt, read-aloud / voice) call `stopByUser()` / `cancelStream()`
 * directly and never pass through here.
 *
 * Why: accidental one-handed taps on the composer's stop button ended long
 * agent runs halfway (Telegram feedback, 2026-10-04..07).
 */
object StopConfirmPolicy {

    /** Appearance pref key; same name as iOS `@AppStorage("chat.confirmBeforeStopping")`. */
    const val SETTINGS_KEY = "chat.confirmBeforeStopping"

    /**
     * [T-stop-mode-longpress] Default OFF (stop at once), as on iOS; opt in from
     * Settings > Appearance, the stop button's long-press, or minis-config.
     */
    const val DEFAULT_ENABLED = false

    enum class TapAction {
        /**
         * [T-stop-choice] Something besides the turn would be lost (a sub agent,
         * or a scheduled task still due): ask "Stop Current Tool Only / Stop
         * All". Replaces the scheduled-tasks-only warning, which never mentioned
         * the sub agents that Stop always ended too.
         */
        CHOOSE_SCOPE,

        /** Ask "Stop this task?" first. */
        CONFIRM_STOP,

        /** Stop at once (the setting is off). */
        STOP_NOW,
    }

    /**
     * Only reached while the stop button is shown, i.e. the conversation is busy.
     * [hasBackground] is [StopSummary.hasBackground]: without background work
     * nothing changes - the setting decides, and by default Stop is immediate.
     */
    fun onTap(hasBackground: Boolean, confirmEnabled: Boolean): TapAction = when {
        hasBackground -> TapAction.CHOOSE_SCOPE
        confirmEnabled -> TapAction.CONFIRM_STOP
        else -> TapAction.STOP_NOW
    }

    /**
     * Whether the dialog's Stop still refers to the task it was opened for.
     * [turnAtOpen] / [turnNow] are the chat loop's live-turn tokens
     * (`LiveTurnGuard.liveGeneration()`, null when no own turn is running).
     * Nothing is stopped once the conversation is idle, and a dialog opened
     * during one turn never stops the next one (a queued prompt that started
     * while the dialog was up has a different token). One opened while only
     * sub agents or timers kept the conversation busy (token null) applies
     * while that is still the case.
     */
    fun confirmStillApplies(turnAtOpen: Long?, turnNow: Long?, isBusy: Boolean): Boolean =
        isBusy && turnAtOpen == turnNow
}

/**
 * [PAR-261028-01] The composer's stop button ignores taps for a moment after a
 * send. In a long chat the send hitches before the button turns into Stop; the
 * user, seeing no change, taps again and lands on the same button - now Stop -
 * ending the task they just sent. Port of iOS `StopTapGuard` (FEAT-261027-13).
 *
 * A send records a deadline, never a flag something has to clear: whether the
 * button is locked is read from the clock when it matters, so a recomposition,
 * a cancelled turn or one that ends inside the window cannot leave it stuck.
 * Times are `SystemClock.elapsedRealtime()` milliseconds. Only stop taps are
 * gated, never a send.
 */
object StopTapGuard {
    /** How long after a send a stop tap is ignored. */
    const val WINDOW_MS = 1_000L

    /** The deadline a send at [sentAtMs] sets. */
    fun lockedUntil(sentAtMs: Long): Long = sentAtMs + WINDOW_MS

    /** Milliseconds the lock still has at [nowMs]; 0 once free. Never more than [WINDOW_MS]. */
    fun remainingMs(nowMs: Long, untilMs: Long?): Long {
        if (untilMs == null) return 0L
        val left = untilMs - nowMs
        return if (left in 1..WINDOW_MS) left else 0L
    }

    fun isLocked(nowMs: Long, untilMs: Long?): Boolean = remainingMs(nowMs, untilMs) > 0
}
