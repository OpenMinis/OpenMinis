package com.openminis.app.service

/**
 * [FIX-261113-12] The start / refresh / stop protocol of a foreground service
 * that is started with startForegroundService().
 *
 * The rule it enforces: **the service is never stopped while a start the
 * system has accepted is still unanswered.** Android marks the service
 * "foreground required" the moment startForegroundService() returns, and
 * clears the mark when the service calls startForeground(). Stopping it in
 * between - Context.stopService(), or a stopSelf() without a start id - makes
 * the system post ForegroundServiceDidNotStartInTimeException at once, with no
 * 5 s wait. That was 14 of 14 crashes in the field logs: every one 1-10 ms
 * after onDestroy, each after an earlier start had been answered correctly.
 *
 * So a stop goes through the live instance's stopSelfResult(answered id),
 * which the system refuses while a newer start is on its way. A refused or
 * impossible stop is remembered ([stopDeferred]) and carried out by the
 * service when it has answered that start ([onStartAnswered]).
 *
 * Pure (no Android types), so the ordering can be tested on the JVM. All
 * methods take one lock: decide-and-dispatch stays atomic, which is what
 * GH#329 (a start dispatched after the stop was decided) needs.
 */
internal class FgsStartGate(private val driver: Driver) {

    interface Driver {
        /** startForegroundService(). False when the system refused it. */
        fun dispatchStart(): Boolean

        /** A live instance that has answered a start is in the foreground. */
        fun isLivePromoted(): Boolean

        /** Any instance exists (created, maybe not yet promoted). */
        fun hasLive(): Boolean

        /** Re-post the live instance's notification in place. */
        fun refreshLive()

        /**
         * stopSelfResult(last answered start id) on the live instance. False
         * when there is no instance, it has answered nothing yet, or the
         * system refused because a newer start is on its way.
         */
        fun stopLiveIfNoStartInFlight(): Boolean
    }

    enum class Outcome { SKIPPED, STARTED, REFUSED, REFRESHED, STOPPED, DEFERRED, NOTHING_TO_STOP }

    private val lock = Any()

    /** Starts the system accepted that the service has not answered yet. */
    private var pending = 0

    /** A stop was decided but could not be carried out yet. */
    private var deferred = false

    val pendingStarts: Int get() = synchronized(lock) { pending }
    val stopDeferred: Boolean get() = synchronized(lock) { deferred }

    /** Run [block] under the gate's lock (the service's in-place notify). */
    fun <T> locked(block: () -> T): T = synchronized(lock) { block() }

    /**
     * Start the service (cold start, or the first reason to run).
     * [shouldRun] is read inside the lock, so a caller that decided to start
     * while another thread emptied the state does not start for nothing.
     */
    fun start(shouldRun: () -> Boolean): Outcome = synchronized(lock) {
        if (!shouldRun()) return Outcome.SKIPPED
        deferred = false
        dispatchLocked()
    }

    /**
     * Refresh a service that should be running. In the foreground already:
     * re-post its notification, with no start command at all - that removes
     * the window a stop could land in. Otherwise this is a (re)start.
     */
    fun update(shouldRun: () -> Boolean): Outcome = synchronized(lock) {
        if (!shouldRun()) return Outcome.SKIPPED
        deferred = false
        if (driver.isLivePromoted()) {
            driver.refreshLive()
            return Outcome.REFRESHED
        }
        dispatchLocked()
    }

    /** A start not tied to tracker state (the scheduled runner's kick). */
    fun startUnconditionally(dispatch: () -> Boolean): Boolean = synchronized(lock) {
        pending++
        var accepted = false
        try {
            accepted = dispatch()
        } finally {
            if (!accepted) pending--
        }
        accepted
    }

    private fun dispatchLocked(): Outcome {
        pending++
        var accepted = false
        try {
            accepted = driver.dispatchStart()
        } finally {
            // Refused or thrown: the system holds no start, so nothing will
            // ever answer it. Leaving the count up would defer every later
            // stop for a start that does not exist.
            if (!accepted) pending--
        }
        return if (accepted) Outcome.STARTED else Outcome.REFUSED
    }

    /** Nothing needs the service any more. */
    fun stop(): Outcome = synchronized(lock) { stopLocked() }

    private fun stopLocked(): Outcome {
        if (driver.stopLiveIfNoStartInFlight()) {
            deferred = false
            return Outcome.STOPPED
        }
        // Not stopped. Either a start is on its way (counted here, or one the
        // system delivers itself), or there is no instance at all.
        if (pending > 0 || driver.hasLive()) {
            deferred = true
            return Outcome.DEFERRED
        }
        deferred = false
        return Outcome.NOTHING_TO_STOP
    }

    /**
     * [FIX-261114-36] A delivered start could not be answered: startForeground()
     * failed for it. It is no longer on its way, so it stops counting -
     * otherwise every later stop would be deferred for a start that nothing
     * will ever answer. Nothing is stopped here: the service still owes the
     * system that call, and its answered id was not advanced, so a later
     * [stop] is refused by the system (or finds no answered id) and deferred
     * until a start does get answered.
     */
    fun onStartUnanswerable() = synchronized(lock) {
        if (pending > 0) pending--
    }

    /**
     * The service has answered a start (startForeground was called for it).
     * [serviceWantsStop]: that start found nothing to run. A deferred stop is
     * dropped when [shouldRun] says something needs the service again.
     * Returns true when the service was stopped here.
     *
     * The count never goes below zero: the system also delivers starts this
     * gate did not dispatch (a START_STICKY revival, the notification's Stop).
     */
    fun onStartAnswered(serviceWantsStop: Boolean, shouldRun: () -> Boolean): Boolean = synchronized(lock) {
        if (pending > 0) pending--
        if (!serviceWantsStop) {
            if (!deferred) return false
            if (shouldRun()) {
                deferred = false
                return false
            }
        }
        // Refused while a newer start is on its way; that one decides again.
        val stopped = driver.stopLiveIfNoStartInFlight()
        if (stopped) deferred = false
        stopped
    }
}
