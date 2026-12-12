package com.openminis.app.agent.userask

/**
 * [PAR-261101-17] Which ask the in-app banner shows. Port of iOS
 * UserAskBannerQueue (FEAT-261030-08). Pure, so the ordering rules run on the
 * JVM; UserAskBannerHost feeds it and draws the result.
 *
 * Strict first come, first served: the banner on screen is never replaced or
 * collapsed by a newer ask, later ones only raise its "+N". It ends when
 * answered or swiped, after [showMs], or when the ask stops being pending, and
 * the next comes up [gapMs] later. An ask is bannered once.
 */
internal class UserAskBannerQueue(
    private val showMs: Long = 5_000,
    private val gapMs: Long = 300,
    private val minResumeMs: Long = 1_000,
) {
    data class Item(val requestId: String, val sessionId: String)

    /** [current] is the ask on the banner; [queued] is the "+N". */
    data class Shown(val current: String?, val expanded: Boolean, val queued: Int)

    private var current: Item? = null
    private val queue = ArrayDeque<Item>()
    private val done = HashSet<String>()
    private var deadline = 0L
    private var remaining: Long? = null
    private var gapUntil = 0L

    val shown: Shown get() = Shown(current?.requestId, remaining != null, queue.size)

    /**
     * Bring the queue up to date. [pending] is oldest first. An ask whose chat
     * is on screen has its card in view and never gets a banner. Away from the
     * app the notifications take over, and nothing comes back on the return.
     */
    fun update(
        pending: List<Item>,
        viewing: (String) -> Boolean,
        keyboardUp: Boolean,
        foreground: Boolean,
        nowMs: Long,
    ) {
        if (!foreground) {
            current = null
            remaining = null
            queue.clear()
            done += pending.map { it.requestId }
            return
        }
        val ids = pending.mapTo(HashSet()) { it.requestId }
        done.retainAll(ids)
        current?.let { if (it.requestId !in ids || viewing(it.sessionId)) end(nowMs) }
        if (current != null && remaining == null && nowMs >= deadline) end(nowMs)
        queue.removeAll { it.requestId !in ids }
        for (item in pending) {
            if (viewing(item.sessionId)) {
                done += item.requestId
                queue.removeAll { it.requestId == item.requestId }
                continue
            }
            if (item.requestId in done || item.requestId == current?.requestId) continue
            if (queue.none { it.requestId == item.requestId }) queue.addLast(item)
        }
        if (current == null && !keyboardUp && nowMs >= gapUntil) {
            queue.removeFirstOrNull()?.let {
                current = it
                deadline = nowMs + showMs
            }
        }
    }

    /** Long press: the time left stops while the answer controls are open. */
    fun expand(nowMs: Long) {
        if (current != null && remaining == null) remaining = (deadline - nowMs).coerceAtLeast(0)
    }

    fun collapse(nowMs: Long) {
        val left = remaining ?: return
        remaining = null
        deadline = nowMs + left.coerceAtLeast(minResumeMs)
    }

    /** Swiped away, or tapped through to its chat. The ask keeps waiting. */
    fun dismiss(nowMs: Long) {
        if (current != null) end(nowMs)
    }

    private fun end(nowMs: Long) {
        current?.let { done += it.requestId }
        current = null
        remaining = null
        gapUntil = nowMs + gapMs
    }
}
