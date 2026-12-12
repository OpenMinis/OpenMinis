package com.openminis.app.widget

/**
 * [FEAT-WIDGET-V1-ANDROID] When a requested widget refresh may run.
 *
 * Two rules from the shared widget spec (section 6):
 *  - a change is followed by a refresh after a quiet [debounceMs] (2 s), so a
 *    burst of writes is one redraw;
 *  - while a reply is streaming the widgets are redrawn at most once per
 *    [streamingIntervalMs] (15 s).
 *
 * A plain debounce would never fire while writes keep arriving less than
 * [debounceMs] apart, so a waiting request is also never held longer than
 * [streamingIntervalMs] after the first change it covers.
 *
 * Pure arithmetic on caller-supplied clock values, so it is unit tested
 * without a clock.
 */
class WidgetRefreshTiming(
    val debounceMs: Long = 2_000L,
    val streamingIntervalMs: Long = 15_000L,
) {
    /**
     * The time at which the pending refresh should run.
     *
     * @param now the time of the newest change.
     * @param firstPendingAt the time of the oldest change not yet drawn.
     * @param lastRefreshAt when the widgets were last redrawn, null if never.
     * @param streaming whether any chat is producing a reply right now.
     */
    fun dueAt(now: Long, firstPendingAt: Long, lastRefreshAt: Long?, streaming: Boolean): Long {
        var due = now + debounceMs
        if (streaming && lastRefreshAt != null) {
            due = maxOf(due, lastRefreshAt + streamingIntervalMs)
        }
        val latest = maxOf(firstPendingAt + streamingIntervalMs, now)
        return minOf(due, latest)
    }
}
